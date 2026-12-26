-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The seat's own beat. The seat's regular work (the networks, the squads,
-- the looks at what it sees, Classic's tasks) falls on fixed ticks of 15 to
-- 300. Several such seats in one match would all do it on the same tick, and
-- the game would stop for the sum of their turns. So each seat's beat is
-- STEP ticks behind that of the computer seat before it.
--
-- STEP shares no factor with any of those intervals, so up to 15 seats never
-- meet on one, and a match has at most 10. The order of the work within a
-- seat's own turns does not change. The first computer seat is not moved: a
-- match with one computer player plays as it did without this.
--
-- The first FROM ticks are played on the match's own beat by every seat, so
-- no seat's opening waits for the others.

local stagger = {}

stagger.ON = true
stagger.STEP = 7
stagger.FROM = 300
stagger.shift = 0

-- Counts the computer seats with a lower player number than this one, beaten
-- ones included, so that the beat holds for the whole match.
function stagger.begin(me)
    stagger.shift = 0
    local players = me:players()
    if not stagger.ON or type(players) ~= "table" then
        return
    end
    local rank = 0
    for _, row in ipairs(players) do
        if row.computer == true and row.player < me.player then
            rank = rank + 1
        end
    end
    stagger.shift = rank * stagger.STEP
end

-- The tick the regular work is timed by: the seat's own.
function stagger.of(tick)
    if tick < stagger.FROM then
        return tick
    end
    return tick - stagger.shift
end

-- Whether a task run every `interval` ticks since the match began moves to
-- the seat's own beat now, and how many ticks after this run its next one
-- is: never more than `interval`, so a task that moves runs early, not late.
function stagger.move(tick, interval)
    if tick < stagger.FROM or stagger.shift % interval == 0 then
        return interval
    end
    return stagger.shift % interval
end

return stagger
