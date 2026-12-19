-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- A waiting squad. When it and the strike group both have members, it moves
-- to the strike group's centre. The timetable is already set.
--
-- At a network level with front.JOIN (the package option `join` until
-- R12, off), the navy's units that need no water join the land army on a
-- map whose starts meet by land. With the option `work` at `split`
-- (front.lua), while the strike group is out each new batch of the squad
-- draws its place and goes on its own to a second front, else keeps the
-- rule below. With the option `tactics` from `gather` up (tactics.lua),
-- while the strike group is launched the squad waits at home until it is a
-- wave of its own, then marches to the group as one. From the
-- cap's minute of R13's option `finish` (finish.lua) the squad goes where
-- its strike group goes.

local finish = require("finish")
local front = require("front")
local squads = require("squads")
local tactics = require("tactics")

local rally = {}

local NAVY = 7

-- front.lua's part; true when the squad has no member left after it.
local function run_front(seat, task)
    local me = seat.me
    if task.squad == NAVY then
        front.join(seat, me.tick or 0)
        if squads.count(me, task.squad) < 1 then
            return true
        end
    end
    return false
end

function rally.run(seat, task)
    local me = seat.me
    if squads.count(me, task.squad) < 1 or squads.count(me, task.source) < 1 then
        return
    end
    if front.active() and front.JOIN then
        local ok, done = pcall(run_front, seat, task)
        if not ok then
            front.fault(done)
        elseif done then
            return
        end
    end
    if finish.on() and finish.rally(me, task.squad, task.source, me.tick or 0) then
        return
    end
    -- R24's `split`: the squad as a group of its own while the strike group
    -- is out (front.work_rally).
    if front.active() and front.work_rally(seat, task) then
        return
    end
    if tactics.rally(seat, task) then
        return
    end
    local center = squads.centroid(me, task.source)
    if center == nil then
        return
    end
    squads.order(me, task.squad, "move", false, nil, squads.fixed_point(center))
end

return rally
