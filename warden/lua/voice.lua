-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The voice (R43 round 30, decision 103): now and then the seat says a line
-- in chat, as an ancient war intelligence that speaks down to the players,
-- at the moments a match turns (voicelines.lua holds the lines). It reads
-- what the rest of the brain already knows: the chance of winning (plan.lua),
-- what the seat has seen (sight.lua), the nukes it aims (nuke.lua), its
-- strike groups' launches (front.lua), the commander duel (tactics.lua), the
-- deaths the engine reports and the chat lines the seat hears. It never
-- orders a unit, never draws from the brain's random stream (it keeps its
-- own), and nothing else reads it, so the seat plays exactly as it would
-- without it.
--
-- It speaks sparingly: GAP ticks after any line (GAP_URGENT for the start,
-- nukes, the turn of the game, a win and replies), at most PER_TEN lines in
-- any ten minutes and PER_HOUR in any hour, never the same line twice in a
-- match, and not within QUIET ticks of another computer player's line, so
-- several such seats do not speak over each other. Seats that meet the same
-- moment (the start, a human's line, the win) would decide in the same tick,
-- before either hears the other: each waits STAGGER ticks for every living
-- computer seat with a lower player number, and by then it has heard the
-- first line and keeps quiet. A moment it cannot speak for waits up to WAIT
-- ticks (a reply REPLY_WAIT), then lapses.
--
-- It speaks to the enemy in their side's words: the lines for one side when
-- every living enemy is of that side, the lines for any other side
-- otherwise. A fault turns it off for the rest of the match (printed once);
-- play goes on.

local enemy = require("enemy")
local stagger = require("stagger")
local facts = require("facts")
local sight = require("sight")
local lines = require("voicelines")

local voice = {}

voice.ON = true
voice.GAP = 7200
voice.GAP_URGENT = 1800
voice.PER_TEN = 3
voice.PER_HOUR = 8
voice.QUIET = 1800
voice.WAIT = 3600
voice.EVERY = 30
voice.PHASE = 19
-- When each moment comes.
voice.START_AT = 180
voice.GREET_AT = 300
voice.CHANCE_HIGH = 0.85
voice.CHANCE_LOW = 0.15
voice.CHANCE_HOLD = 1800
voice.COMMANDER_LOW = 0.35
voice.STALEMATE_FROM = 36000
voice.STALEMATE_QUIET = 18000
voice.STALEMATE_EVERY = 36000
voice.HOUR = 108000
voice.TWO_HOURS = 216000
voice.FACTORIES = 2
voice.WAVE_WINDOW = 1800
voice.WAVE_METAL = 1500
voice.WAVE_RATIO = 2
voice.WAVE_EVERY = 18000
voice.ADVANCE_EVERY = 18000
voice.NUKED_BUILDINGS = 10
voice.NUKED_TICKS = 90
voice.REPLY_EVERY = 3600
voice.REPLY_SHARE = 2
voice.REPLY_WAIT = 600
voice.STAGGER = 90
-- What says a line (a test puts its own here); brain.say when nil.
voice.say = nil

local FIGHTING = {army = true, air = true, ship = true, defence = true}
-- The lines that wait only GAP_URGENT after another. The allies' greeting and their word that the end is near
-- come a GAP_URGENT after the enemy's start and victory lines, said at the same moments.
local URGENT = {start = true, nuke_launch = true, nuked = true, victory = true, defeat = true, win = true,
    ally_greet = true, ally_victory = true, ally_win = true, ally_help = true, reply = true}

local state = nil

local function fresh()
    return {
        said = {},
        used = {},
        done = {},
        pending = {},
        last = -math.huge,
        heard_computer = -math.huge,
        last_reply = -math.huge,
        audience = "other",
        seed = 2463534242,
        high_since = nil,
        low_since = nil,
        aims = 0,
        launches = 0,
        factories = 0,
        kills = {},
        losses = {},
        buildings_lost = {},
        own = {},
        commander = nil,
        last_fight = 0,
        last_stalemate = -math.huge,
        last_wave = -math.huge,
        last_advance = -math.huge,
        silo_seen = false,
    }
end

voice.disabled = false
voice.count = 0

local function fault(problem)
    if not voice.disabled then
        voice.disabled = true
        print("voice: off: " .. tostring(problem))
    end
end

-- The voice's own random stream (xorshift), so the brain's stream is never drawn from. The engine keeps the
-- match seed from brains, so the stream starts from the match's own facts (voice.setup) and takes in the
-- seat's state at each line (stir): the same lines come in another order from match to match, and every
-- machine in a match draws the same ones.
local function mix(seed, text)
    local hash = seed
    for index = 1, #text do
        hash = ((hash ~ text:byte(index)) * 16777619) & 0xFFFFFFFF
    end
    return hash ~= 0 and hash or 2463534242
end

local function stir(me, tick)
    local count = type(me.unit_count) == "function" and me:unit_count() or 0
    state.seed = mix(state.seed, string.format("%d %d %d %d", tick, count,
        math.floor(facts.number_of(me.metal or 0) * 16), math.floor(facts.number_of(me.energy or 0) * 16)))
end

local function random_below(n)
    local x = state.seed
    x = x ~ ((x << 13) & 0xFFFFFFFF)
    x = x ~ (x >> 17)
    x = x ~ ((x << 5) & 0xFFFFFFFF)
    state.seed = x & 0xFFFFFFFF
    return state.seed % n
end

local function players(me)
    if type(me.players) ~= "function" then
        return {}
    end
    local ok, rows = pcall(me.players, me)
    return ok and type(rows) == "table" and rows or {}
end

-- The enemy's side in the voice's words: arm, core or other.
local function audience_of(me)
    local sides = game ~= nil and game.mod ~= nil and game.mod.sides or nil
    local found = nil
    for _, row in ipairs(players(me)) do
        if type(row) == "table" and row.allied == false and row.alive ~= false and row.player ~= me.player then
            local index = facts.number_of(row.side or -1)
            local name = nil
            if type(sides) == "table" and type(sides[index + 1]) == "table" then
                name = tostring(sides[index + 1].name or ""):upper()
            elseif sides == nil then
                name = index == 0 and "ARM" or (index == 1 and "CORE" or "")
            end
            local word = name == "ARM" and "arm" or (name == "CORE" and "core" or "other")
            if found == nil then
                found = word
            elseif found ~= word then
                return "other"
            end
        end
    end
    return found or "other"
end

local function has_allies(me)
    for _, row in ipairs(players(me)) do
        if type(row) == "table" and row.allied == true and row.player ~= me.player and row.alive ~= false then
            return true
        end
    end
    return false
end

local function row_of(me, player)
    for _, row in ipairs(players(me)) do
        if type(row) == "table" and row.player == player then
            return row
        end
    end
    return nil
end

-- The lines a scenario offers the audience, not yet said.
local function choices(scenario, audience)
    local set = lines[scenario]
    if set == nil then
        return {}
    end
    local out = {}
    local function add(list)
        for _, text in ipairs(list or {}) do
            if not state.used[text] then
                out[#out + 1] = text
            end
        end
    end
    if set[audience] ~= nil then
        add(set[audience])
    elseif audience ~= "other" and set.other ~= nil and set.any == nil then
        add(set.other)
    end
    add(set.any)
    return out
end

local function room(tick, urgent)
    if tick - state.last < (urgent and voice.GAP_URGENT or voice.GAP) then
        return false
    end
    if tick - state.heard_computer < voice.QUIET then
        return false
    end
    local ten, hour = 0, 0
    for _, at in ipairs(state.said) do
        if tick - at < 18000 then
            ten = ten + 1
        end
        if tick - at < 108000 then
            hour = hour + 1
        end
    end
    return ten < voice.PER_TEN and hour < voice.PER_HOUR
end

-- How many living computer seats have a lower player number than this one.
local function rank_of(me)
    local rank = 0
    for _, row in ipairs(players(me)) do
        if type(row) == "table" and row.computer == true and row.alive ~= false and row.player < me.player then
            rank = rank + 1
        end
    end
    return rank
end

-- Says one of a scenario's lines to `to` now, if the pacing allows (and, for a moment that came at `since`,
-- this seat's stagger has passed); true when it did.
local function speak(me, scenario, to, tick, list, since)
    local urgent = URGENT[scenario] == true
    if not room(tick, urgent) then
        return false
    end
    if since ~= nil and tick - since < 9 * voice.STAGGER and tick - since < rank_of(me) * voice.STAGGER then
        return false
    end
    local options = list or choices(scenario, state.audience)
    if #options == 0 then
        return true
    end
    stir(me, tick)
    local text = options[random_below(#options) + 1]
    local ok, sent = pcall(voice.say or brain.say, text, to)
    if not ok or sent ~= true then
        return false
    end
    state.used[text] = true
    state.last = tick
    state.said[#state.said + 1] = tick
    voice.count = voice.count + 1
    print(string.format("voice: tick %d %s to %s: %s", tick, scenario, tostring(to), text))
    return true
end

-- A moment: said now, or kept until the pacing and the stagger allow, for `wait` ticks (WAIT when nil).
local function moment(me, scenario, to, tick, list, wait)
    if not speak(me, scenario, to, tick, list, tick) then
        state.pending[#state.pending + 1] = {scenario = scenario, to = to, list = list, since = tick,
            until_tick = tick + (wait or voice.WAIT)}
    end
end

local function once(me, scenario, to, tick)
    if state.done[scenario] then
        return
    end
    state.done[scenario] = true
    moment(me, scenario, to, tick)
end

local function fighting_metal(type_index)
    local info = facts.info[type_index]
    if info == nil or info.is_commander then
        return nil
    end
    if FIGHTING[enemy.role_of(type_index)] then
        return math.max(0, info.cost_m or 0)
    end
    return nil
end

local function sum_since(list, tick)
    local total, kept = 0, {}
    for _, entry in ipairs(list) do
        if tick - entry.tick <= voice.WAVE_WINDOW then
            total = total + entry.metal
            kept[#kept + 1] = entry
        end
    end
    return total, kept
end

-- The share of health the seat's commander has left, nil without one. Its
-- handle is found once (the first commander among the seat's units) and kept.
local function commander_health(me)
    if state.commander == nil then
        local list = me:units()
        for index = 1, #list do
            local info = facts.info[list[index].type_index or 0]
            if info ~= nil and info.is_commander then
                state.commander = list[index]
                break
            end
        end
        if state.commander == nil then
            state.commander = false
        end
    end
    local unit = state.commander
    if unit == false or unit.alive == false or unit.health == nil or unit.max_health == nil then
        return nil
    end
    local most = facts.number_of(unit.max_health)
    return most > 0 and facts.number_of(unit.health) / most or nil
end

function voice.setup(me)
    state = fresh()
    voice.disabled = false
    voice.count = 0
end

-- The stream's start, on the voice's first turn (once the match has placed its players): the seat, the map,
-- the mod and every player's name, side and start.
local function seed_from_match(me)
    local map = game ~= nil and game.map or nil
    local mod = game ~= nil and game.mod or nil
    local words = {tostring(me.player), tostring(me.level), map ~= nil and tostring(map.name) or "-",
        mod ~= nil and tostring(mod.id) or "-"}
    for _, row in ipairs(players(me)) do
        if type(row) == "table" then
            words[#words + 1] = string.format("%s/%s/%d/%d/%d", tostring(row.player), tostring(row.name),
                math.floor(facts.number_of(row.side or -1)), math.floor(facts.number_of(row.start_x or 0)),
                math.floor(facts.number_of(row.start_z or 0)))
        end
    end
    state.seed = mix(2166136261, table.concat(words, "|"))
    state.seeded = true
end

local function tick_turn(me, tick)
    local plan = require("plan")
    local nuke = require("nuke")
    local front = require("front")
    local tactics = require("tactics")
    if not state.seeded then
        seed_from_match(me)
    end
    -- Moments kept for the pacing.
    local kept = {}
    for _, wait in ipairs(state.pending) do
        if tick <= wait.until_tick and not speak(me, wait.scenario, wait.to, tick, wait.list, wait.since) then
            kept[#kept + 1] = wait
        end
    end
    state.pending = kept
    if tick >= voice.START_AT and not state.done.start then
        state.audience = audience_of(me)
        once(me, "start", "enemies", tick)
    end
    if tick >= voice.GREET_AT and not state.done.ally_greet and has_allies(me) then
        once(me, "ally_greet", "allies", tick)
    end
    -- First contact, an enemy silo.
    if not state.done.contact or not state.silo_seen then
        for _, entry in pairs(sight.memory) do
            local role = enemy.role_of(entry.type)
            if not state.done.contact and (role == "army" or role == "air" or role == "ship") then
                once(me, "contact", "enemies", tick)
            end
            if not state.silo_seen and nuke.kind_of(entry.type) == "launcher" then
                state.silo_seen = true
                once(me, "silo", "enemies", tick)
            end
        end
    end
    -- The turn of the game.
    local chance = plan.chance
    if chance ~= nil and plan.enemy_seen ~= nil then
        if chance >= voice.CHANCE_HIGH then
            state.high_since = state.high_since or tick
            if tick - state.high_since >= voice.CHANCE_HOLD then
                once(me, "victory", "enemies", tick)
                if has_allies(me) then
                    once(me, "ally_victory", "allies", tick)
                end
            end
        else
            state.high_since = nil
        end
        if chance <= voice.CHANCE_LOW then
            state.low_since = state.low_since or tick
            if tick - state.low_since >= voice.CHANCE_HOLD then
                once(me, "defeat", "enemies", tick)
            end
        else
            state.low_since = nil
        end
    end
    local health = commander_health(me)
    if health ~= nil and health < voice.COMMANDER_LOW then
        once(me, "defeat", "enemies", tick)
    end
    -- Nukes it aims.
    local aims = nuke.counts ~= nil and nuke.counts.aims or 0
    if aims > state.aims then
        state.aims = aims
        moment(me, "nuke_launch", "enemies", tick)
    end
    -- A long quiet, and the long game.
    if tick >= voice.STALEMATE_FROM and tick - state.last_fight >= voice.STALEMATE_QUIET
        and tick - state.last_stalemate >= voice.STALEMATE_EVERY then
        state.last_stalemate = tick
        moment(me, "stalemate", "enemies", tick)
    end
    if tick >= voice.HOUR then
        once(me, "hour", "all", tick)
    end
    if tick >= voice.TWO_HOURS then
        once(me, "two_hours", "all", tick)
    end
    -- Waves broken either way.
    local killed, kills = sum_since(state.kills, tick)
    local lost, losses = sum_since(state.losses, tick)
    state.kills, state.losses = kills, losses
    if tick - state.last_wave >= voice.WAVE_EVERY then
        if killed >= voice.WAVE_METAL and killed >= voice.WAVE_RATIO * lost then
            state.last_wave = tick
            moment(me, "wave_won", "enemies", tick)
        elseif lost >= voice.WAVE_METAL and lost >= voice.WAVE_RATIO * killed then
            state.last_wave = tick
            moment(me, "wave_lost", "enemies", tick)
        end
    end
    -- Its strike groups' launches, to its allies.
    local launches = front.counts ~= nil and front.counts.launches or 0
    if launches > state.launches then
        state.launches = launches
        if tick - state.last_advance >= voice.ADVANCE_EVERY and has_allies(me) then
            state.last_advance = tick
            moment(me, "ally_advance", "allies", tick)
        end
    end
    -- The commander duel.
    local duel = tactics.counts ~= nil and tactics.counts.duel or nil
    if duel ~= nil and (duel.walks or 0) > 0 then
        once(me, "duel", "enemies", tick)
    end
    -- The unit limit.
    local limit = game ~= nil and game.unit_limit or nil
    if limit ~= nil and type(me.unit_count) == "function" and me:unit_count() >= facts.number_of(limit) then
        once(me, "limit", "enemies", tick)
    end
end

function voice.tick(me, tick)
    if not voice.ON or voice.disabled or state == nil or stagger.of(tick) % voice.EVERY ~= voice.PHASE then
        return
    end
    local ok, problem = pcall(tick_turn, me, tick)
    if not ok then
        fault(problem)
    end
end

-- One of the seat's units finished: what its death would cost, kept by id,
-- since a dead unit's handle no longer reads its type.
function voice.finished(unit)
    if not voice.ON or voice.disabled or state == nil or unit == nil or unit.type_index == nil then
        return
    end
    local info = facts.info[unit.type_index]
    if info ~= nil then
        state.own[unit.id] = {metal = fighting_metal(unit.type_index), building = not info.mobile}
    end
end

-- A death the engine reports (before sight.lua forgets it): kills and losses,
-- the enemy's plants, and a blow that takes many of the seat's buildings at once.
function voice.destroyed(me, unit)
    if not voice.ON or voice.disabled or state == nil or unit == nil then
        return
    end
    local ok, problem = pcall(function()
        local tick = me.tick or 0
        local own = state.own[unit.id]
        if own ~= nil then
            state.own[unit.id] = nil
            if own.metal ~= nil then
                state.losses[#state.losses + 1] = {tick = tick, metal = own.metal}
                state.last_fight = tick
            end
            if own.building and not state.done.nuked then
                local recent = {tick}
                for _, at in ipairs(state.buildings_lost) do
                    if tick - at <= voice.NUKED_TICKS then
                        recent[#recent + 1] = at
                    end
                end
                state.buildings_lost = recent
                if #recent >= voice.NUKED_BUILDINGS then
                    once(me, "nuked", "enemies", tick)
                end
            end
            return
        end
        local entry = sight.memory[unit.id]
        if entry == nil or (entry.build or 0) < 0.999 then
            return
        end
        local metal = fighting_metal(entry.type)
        if metal ~= nil then
            state.kills[#state.kills + 1] = {tick = tick, metal = metal}
            state.last_fight = tick
        end
        if facts.is_plant(facts.info[entry.type]) and state.factories < voice.FACTORIES then
            state.factories = state.factories + 1
            moment(me, "factory", "enemies", tick)
        end
    end)
    if not ok then
        fault(problem)
    end
end

-- A player stops playing: an ally fallen, or the last enemy gone.
function voice.defeated(me, player)
    if not voice.ON or voice.disabled or state == nil then
        return
    end
    local ok, problem = pcall(function()
        local tick = me.tick or 0
        local row = row_of(me, player)
        if row ~= nil and row.allied == true and player ~= me.player then
            moment(me, "ally_fallen", "allies", tick)
            return
        end
        for _, other in ipairs(players(me)) do
            if type(other) == "table" and other.allied == false and other.player ~= me.player
                and other.player ~= player and other.alive ~= false then
                return
            end
        end
        -- The match ends on this death, so there is time for one line, to everyone: with allies, their line or
        -- the enemy's, drawn.
        if has_allies(me) and random_below(2) == 0 then
            once(me, "ally_win", "all", tick)
        else
            once(me, "win", "all", tick)
        end
    end)
    if not ok then
        fault(problem)
    end
end

local function holds(text, word)
    local padded = " " .. text .. " "
    return padded:find("[^%w]" .. word:gsub("%s", "[^%%w]+") .. "[^%w]") ~= nil
end

-- A chat line the seat hears: another computer player's line keeps it quiet a while; a human's may be answered.
function voice.heard(me, from, text, to)
    if not voice.ON or voice.disabled or state == nil or from == me.player or type(text) ~= "string" then
        return
    end
    local ok, problem = pcall(function()
        local tick = me.tick or 0
        local row = row_of(me, from)
        if row ~= nil and row.computer == true then
            state.heard_computer = tick
            return
        end
        if tick - state.last_reply < voice.REPLY_EVERY then
            return
        end
        local said = text:lower()
        if row ~= nil and row.allied == true and to == "allies" then
            for _, word in ipairs({"help", "assist", "attack"}) do
                if holds(said, word) then
                    state.last_reply = tick
                    moment(me, "ally_help", from, tick, nil, voice.REPLY_WAIT)
                    return
                end
            end
            return
        end
        if random_below(voice.REPLY_SHARE) ~= 0 then
            return
        end
        for _, group in ipairs(lines.replies) do
            local match = group.question and said:find("%?%s*$") ~= nil
            for _, word in ipairs(group.words or {}) do
                if holds(said, word) then
                    match = true
                end
            end
            if match then
                local options = {}
                for _, line in ipairs(group.lines) do
                    if not state.used[line] then
                        options[#options + 1] = line
                    end
                end
                if #options > 0 then
                    state.last_reply = tick
                    moment(me, "reply", to == "all" and "all" or from, tick, options, voice.REPLY_WAIT)
                end
                return
            end
        end
    end)
    if not ok then
        fault(problem)
    end
end

function voice.status()
    return string.format("voice %s said %d", voice.disabled and "off" or (voice.ON and "on" or "muted"), voice.count)
end

return voice
