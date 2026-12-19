-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- R43 round 20, the levels' features (the maintainer: "Gate features behind each level (i.e. kiting, commander
-- pursuit etc), to give a range of difficulties, where hard is all enabled", and "nuke and anti-nukes is a good
-- one"). Before, Learned (medium) played as Learned and Learned (easy) only drew its builds more loosely.
--
-- Hard (`learned`, and the comparison levels) plays every feature. Medium leaves out nukes and anti-nukes, the
-- pursuit of the enemy commander (its worth as a target and the groups that head for it) and kiting, and goes
-- all in from minute 80 rather than 60. Easy leaves those out too, and also focus fire on damaged units, the
-- massed waves and regrouping, radar tracking in the seat's awareness, the safe commander, replacing extractors
-- and structures, and upgrades; it never goes all in, and its groups are looked at half as often. The draw's
-- looseness is choice.lua's (temperature 1, 1.3 and 2).

local levels = {}

-- What each level leaves out, by feature; a feature not named plays.
levels.OFF = {
    ["learned-medium"] = {nukes = true, commander_pursuit = true, kiting = true},
    ["learned-easy"] = {
        nukes = true, commander_pursuit = true, kiting = true, focus_fire = true, massing = true,
        radar_tracking = true, safe_commander = true, replacing = true, upgrades = true, slow_beat = true,
    },
}
-- The finishing option at each level (finish.lua), over the package's.
levels.FINISH = {["learned-medium"] = "all-in-80", ["learned-easy"] = "none"}
levels.level = nil
levels.off = {}
levels.base_beat = nil

-- Sets each module's switches for `level` and returns the options the modules set up with: a copy of
-- `options` with the level's finishing option.
function levels.apply(level, options)
    levels.level = level
    local off = levels.OFF[level] or {}
    levels.off = off
    local tactics = require("tactics")
    if off.nukes then
        require("nuke").ON = false
    end
    if off.commander_pursuit then
        tactics.COMMANDER_WORTH = 1
        require("front").COMMANDER_LEAD_ON = false
    end
    if off.kiting then
        tactics.KITE_ON = false
    end
    if off.focus_fire then
        tactics.FOCUS_FROM = tactics.RANK.focus
    end
    if off.massing then
        require("front").MASS_ON = false
    end
    if off.radar_tracking then
        require("sight").TRACK_ON = false
    end
    if off.safe_commander then
        require("commander").SAFE_ON = false
    end
    if off.replacing then
        require("replace").ON = false
    end
    if off.upgrades then
        require("tasks.structures").UPGRADE_ON = false
    end
    levels.base_beat = levels.base_beat or tactics.BEAT
    tactics.BEAT = off.slow_beat and 2 * levels.base_beat or levels.base_beat
    local finish = levels.FINISH[level]
    if finish == nil or type(options) ~= "table" then
        return options
    end
    local out = {}
    for key, value in pairs(options) do
        out[key] = value
    end
    out.finish = finish
    return out
end

-- One status-line part: the level and what it leaves out.
function levels.status()
    local names = {}
    for name in pairs(levels.off) do
        names[#names + 1] = name
    end
    table.sort(names)
    return string.format("level %s off %s", tostring(levels.level), #names > 0 and table.concat(names, ",") or "none")
end

return levels
