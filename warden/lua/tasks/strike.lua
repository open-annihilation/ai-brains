-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- A strike group. It recruits from its source squad, holds at home until it
-- is large enough to launch, and then attacks the nearest enemy. The
-- timetable is already set. With no enemy in sight it patrols toward the
-- nearest lead (squads.nearest_enemy).
--
-- At a network level the group plays front.lua's rules (README.md,
-- "Finishing the game"): by default Classic's rule above, but for passing
-- over a place no unit of the group can reach while another is reachable;
-- the package options add the ratio launch and the pull-back, R24's
-- `work` the launch on a strong player's go draw and where a launched group
-- heads (front.work_strike), and R12's `defence` (defend.lua) the hold
-- while the first wave is due, the land group's wait at the hold point on
-- the approach and the strike at the enemy's economy after a wave breaks. R13's `finish`
-- (finish.lua) the commander strike, with no retreat from its minute. A
-- fault there turns those rules off and Classic's play on. With the package
-- option `tactics` from `gather` up, a launched group's orders are the
-- tactical layer's (tactics.lua): front.lua chooses the target, and the
-- layer marches the group to it as one and fights.

local defend = require("defend")
local finish = require("finish")
local front = require("front")
local plan = require("plan")
local squads = require("squads")
local tactics = require("tactics")

local strike = {}

local LAND_STRIKE = 2

-- front.lua's rule for the group, in Classic's order: the value network's
-- retreat, home when not attacking (a group with no home attacks) or when
-- it has nowhere to go, the launch, and the order. The work's rule comes
-- after front.decide and before the value network's retreat. While the
-- prepare rule holds (defend.lua) the land group's home is the hold point.
local function run_front(seat, task, count)
    local me = seat.me
    if front.JOIN and task.squad ~= LAND_STRIKE then
        front.join(seat, me.tick or 0)
        count = squads.count(me, task.squad)
        if count < 1 then
            return
        end
    end
    local attack, target, why, who = front.decide(seat, task, count)
    local decided = attack
    attack, target, why, who = front.work_strike(seat, task, count, attack, target, why, who)
    local worked = attack
    local planned_retreat = false
    local defending = why == "defend"
    -- From the finishing option's minute no retreat calls a group home
    -- (finish.lua).
    local all_in = why == "finish" and finish.allin(me.tick or 0)
    if not defending and not all_in then
        local planned = plan.attack(task, count)
        if planned ~= nil then
            planned_retreat = attack and not planned
            attack = planned
        end
    end
    if attack and target == nil then
        -- Nothing known to go to (or, with the leads on, nothing the
        -- group's units reach): it waits at home rather than standing
        -- wherever its last order left it.
        attack = false
    end
    if not attack then
        local home = defend.home(task, me.tick or 0) or squads.home(me)
        if home ~= nil then
            if task.attacking ~= 0 then
                front.counts.pullbacks = front.counts.pullbacks + 1
                -- R43 round 10: why a launched group came home.
                local because = planned_retreat and "value" or (target == nil and worked and "no_target")
                    or (not decided and "rule") or "work"
                front.pull_reasons[because] = (front.pull_reasons[because] or 0) + 1
            end
            task.attacking = 0
            tactics.home(task)
            squads.order(me, task.squad, "move", false, nil, squads.fixed_point(home))
            return
        end
    end
    if defending then
        -- An enemy near home is fought, and the group is still not launched:
        -- once it is gone the launch rule decides again.
        front.counts.defends = front.counts.defends + 1
        task.attacking = 0
        if not tactics.engage(task, target, why, who) then
            front.order(me, task.squad, target, why, who)
        end
        return
    end
    if task.attacking == 0 then
        -- R43 round 16: the wave's size and tick, for front.lua's regroup.
        task.launch_count = count
        task.launch_tick = me.tick or 0
        plan.note_attack(me.tick or 0)
        front.counts.launches = front.counts.launches + 1
        if why == "punish" then
            defend.note_strike()
        end
    end
    task.attacking = 1
    if not tactics.engage(task, target, why, who) then
        front.order(me, task.squad, target, why, who)
    end
end

function strike.run(seat, task)
    local me = seat.me
    -- At a network level the recruit's shedding is bounded by
    -- front.SCAN_LIMIT, so one run's work stays bounded.
    squads.recruit(me, task, task.source, task.merge_radius, front.active() and front.SCAN_LIMIT or nil)
    if front.active() then
        -- R24's `work`: at home the group takes the whole waiting squad.
        front.work_gather(me, task)
    end
    local count = squads.count(me, task.squad)
    if count < 1 then
        return
    end
    if front.active() then
        local ok, problem = pcall(run_front, seat, task, count)
        if ok then
            return
        end
        front.fault(problem)
    end
    local attack = false
    if count > task.min_size then
        attack = task.attacking ~= 0 or count >= task.launch
    end
    -- The value network's retreat and, when plan.DEFEND_HOLDS, the
    -- strategy's defend posture (plan.lua); nil keeps Classic's rule.
    local planned = plan.attack(task, count)
    if planned ~= nil then
        attack = planned
    end
    if not attack then
        local home = squads.home(me)
        if home ~= nil then
            task.attacking = 0
            squads.order(me, task.squad, "move", false, nil, squads.fixed_point(home))
            return
        end
    end
    if task.attacking == 0 then
        plan.note_attack(me.tick or 0)
    end
    task.attacking = 1
    local center = squads.centroid(me, task.squad) or {x = 0, y = 0, z = 0}
    local target = squads.nearest_enemy(seat, task, center)
    if target == nil then
        return
    end
    if type(target) == "table" then
        -- No enemy in sight: patrol toward where one was last seen.
        squads.order(me, task.squad, "patrol", false, nil, squads.fixed_point(target.point))
        return
    end
    squads.order(me, task.squad, "attack", false, target, nil)
end

return strike
