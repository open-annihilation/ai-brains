-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The draws Classic takes from the match's shared stream, taken here from
-- the brain's own stream (brain.random). Only Classic is given the shared
-- stream and its set-up copy, so every draw Classic makes with a bound
-- comes from this one function instead. The bound rules are the shared
-- stream's: an integer from 0 to 4294967295, and the result is from 0 up
-- to but not including the bound, or 0 when the bound is 0.

local rng = {}

function rng.below(bound)
    if type(bound) ~= "number" then
        return 0
    end
    local whole = math.tointeger(bound)
    if whole == nil then
        whole = math.modf(bound)
    end
    whole = whole & 0xFFFFFFFF
    if whole <= 1 then
        return 0
    end
    return brain.random(whole) - 1
end

return rng
