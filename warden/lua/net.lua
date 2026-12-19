-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The production network, when the package carries one. Its id is
-- `production`; it takes one input, `options`, a tensor of
-- {columns, 64, 1}: every column of rows.COLUMNS (scaled as rows.lua
-- scales them, then standardised with the network's scaler) for 64
-- options of the builder's menu.
-- It answers `scores`, one per row; a 1x1 convolution scores each row
-- alone, so a menu longer than 64 is scored 64 rows at a time, and the
-- menus of several builders that pick in the same turn share one run
-- (`net.plan`, `net.score_packs`), each getting exactly the scores it
-- would get alone. The
-- networks are P07's models trained again on the brain's columns
-- (`data/openings/brainnet.py`), assembled into the local package by
-- `data/brainpack/pack.py`; the committed package carries none, and a level
-- that plays then raises (choice.lua, required.lua): no network, no pick.

local rng = require("rng")
local rows = require("rows")

local net = {}

net.ID = "production"
net.SLOTS = 64
net.runs = 0
net.misses = 0
-- Option rows scored in runs, and runs that held more than one menu.
net.rows_scored = 0
net.shared_runs = 0
-- Network runs one turn may make. A run costs about a quarter of a tick's
-- instruction allowance with its rows; a turn where many builders pick at
-- once could otherwise run past the turn's 250 milliseconds on a busy
-- computer. Builders that pick in one turn share runs (choice.lua,
-- `prepare`); a builder past the budget waits for the next turn.
net.TURN_BUDGET = 6
net.turn_runs = 0
net.over_budget = 0

function net.budget_left()
    return net.TURN_BUDGET - net.turn_runs
end

-- The turn ends (brain.lua, after Classic's tasks).
function net.end_turn()
    net.turn_runs = 0
end

local handle = nil
local scaler = nil
local looked = false

-- The network, and the scaler it was trained with (`lua/scalers/<id>.lua`,
-- which pack.py writes beside every network): column c of a row goes in as
-- (x - mean[c]) * scale[c], held within plus or minus `clip`, and as 0
-- where `when[c]` names a flag column that is set (context columns only).
function net.available()
    if not looked then
        looked = true
        local ok, found = pcall(brain.network, net.ID)
        if ok then
            local loaded = require("scalers." .. net.ID)
            -- A network trained with the route columns takes all of them;
            -- one trained on P07's columns (version 0.4's) takes them
            -- without the route columns (rows.use_columns).
            if #loaded.mean ~= #loaded.scale or not rows.use_columns(#loaded.mean) then
                error("net: the scaler of " .. net.ID .. " has " .. #loaded.mean .. " columns, not " .. #rows.COLUMNS)
            end
            local first_context = #rows.STATIC + #rows.DYNAMIC + 1
            for column, flag in pairs(loaded.when or {}) do
                local full, full_flag = rows.full_column(column), rows.full_column(flag)
                if full == nil or full_flag == nil or full < first_context or full_flag < first_context
                    or full > #rows.COLUMNS or full_flag > #rows.COLUMNS then
                    error("net: the scaler of " .. net.ID .. " zeroes column " .. column .. " by " .. flag
                        .. ", outside the context columns")
                end
            end
            handle = found
            scaler = loaded
        end
    end
    return handle ~= nil
end

local function run_once(values, features)
    local out = handle:run({options = brain.tensor(values, {features, net.SLOTS, 1})})
    net.runs = net.runs + 1
    net.turn_runs = net.turn_runs + 1
    local tensor = out.scores
    if tensor == nil then
        net.misses = net.misses + 1
    end
    return tensor
end

-- Every option's score, in menu order, or nil.
function net.scores(decision)
    if decision == nil or not net.available() then
        return nil
    end
    local scores = {}
    local first = 1
    while first <= decision.count do
        local values, features = rows.full(decision, net.SLOTS, first, scaler)
        local tensor = run_once(values, features)
        if tensor == nil then
            return nil
        end
        local used = math.min(decision.count - first + 1, net.SLOTS)
        net.rows_scored = net.rows_scored + used
        for at = 1, used do
            scores[first + at - 1] = tensor:get(at):raw() / 65536
        end
        first = first + net.SLOTS
    end
    return scores
end

-- Which run of this turn each menu goes in, for menus of `counts` options
-- in the order given: the first run with room for the whole menu, a new
-- run while the turn's budget lasts, or nil (the builder is left out and
-- waits for the next turn). A menu longer than one run is left out too. Returns the run of each menu and how many runs are used.
function net.plan(counts)
    local free = {}
    local runs = {}
    local budget = net.budget_left()
    for at, count in ipairs(counts) do
        local chosen = nil
        if count >= 1 and count <= net.SLOTS then
            for run = 1, #free do
                if free[run] >= count then
                    chosen = run
                    break
                end
            end
            if chosen == nil and #free < budget then
                free[#free + 1] = net.SLOTS
                chosen = #free
            end
            if chosen ~= nil then
                free[chosen] = free[chosen] - count
            end
        end
        runs[at] = chosen
    end
    return runs, #free
end

-- Scores for packs of decisions, one run a pack (each pack's menus fit
-- in one run): decision -> its scores in menu order. A pack whose run
-- answers nothing gives its decisions none.
function net.score_packs(packs)
    local scored = {}
    if not net.available() then
        return scored
    end
    for _, pack in ipairs(packs) do
        if #pack > 0 then
            local values, features, starts = rows.pack(pack, net.SLOTS, scaler)
            local tensor = run_once(values, features)
            if tensor ~= nil then
                if #pack > 1 then
                    net.shared_runs = net.shared_runs + 1
                end
                for at, decision in ipairs(pack) do
                    local scores = {}
                    local slot = starts[at] - 1
                    for row = 1, decision.count do
                        scores[row] = tensor:get(slot + row):raw() / 65536
                    end
                    net.rows_scored = net.rows_scored + decision.count
                    scored[decision] = scores
                end
            end
        end
    end
    return scored
end

-- The best row, from 0 (the first of equal scores).
function net.best(scores)
    local best, row = nil, nil
    for at = 1, #scores do
        if best == nil or scores[at] > best then
            best, row = scores[at], at
        end
    end
    return row ~= nil and row - 1 or nil
end

-- A row drawn from the softmax of the scores over `temperature`, from 0.
-- The draw is the brain's own random stream.
function net.sample(scores, temperature)
    local top = nil
    for at = 1, #scores do
        if top == nil or scores[at] > top then
            top = scores[at]
        end
    end
    if top == nil then
        return nil
    end
    local weights, total = {}, 0
    for at = 1, #scores do
        local weight = math.exp((scores[at] - top) / temperature)
        weights[at] = weight
        total = total + weight
    end
    local draw = rng.below(1000000) / 1000000 * total
    for at = 1, #scores do
        draw = draw - weights[at]
        if draw < 0 then
            return at - 1
        end
    end
    return #scores - 1
end

-- The menu row the level takes, from 0, or nil: the best at temperature
-- 0, a draw otherwise.
function net.choose(decision, temperature)
    local scores = net.scores(decision)
    if scores == nil then
        return nil
    end
    if temperature == nil or temperature <= 0 then
        return net.best(scores)
    end
    return net.sample(scores, temperature)
end

return net
