-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Routes between starts.
--
-- `routes.begin` at match start only records that work has not started.
-- `routes.advance` once a tick asks `game.map` for one slice: the match's
-- unit types, the occupied seats, a route for one family, a harbour, or the
-- ship body. `map:route` is the engine's own search. The learned brain runs
-- it at match start (`brains/learned/lua/routes.lua` is this file, byte for
-- byte) and gives the answer to the production network; the training probe
-- (`data/openings/routecols.py`) runs it for every pair of a map's starts.
--
-- `routes.solve` still runs the same dial offline on a grid the Python tool
-- writes. That checks the translation. It is not the live path.
--
-- Families are the movement numbers, never a class name. The name is only
-- the argument `map:passable` and `map:route` take after the numbers have
-- chosen the class. `steep` is slope 25 or more. A pair no surface family
-- connects is air. A map is air when most of its pairs are. Reach is asked
-- with `map:route`, which reads the terrain whether or not the seat has
-- seen it; `map:reachable` without full awareness treats a cell the seat
-- has not seen as open, and the learned brain has no full awareness.

local routes = {
    ready = false,
    result = nil,
    -- Filled from the archive's distribution. routes.configure overrides them.
    water_max = 0.10,
    shortcut = 0.90,
    flank = 0.60,
    grid = 0,
    cutoff = 0.0,
    harbour_r = 48,
    harbour_cap = 48,
    games_floor = 10,
    pond_min = 2000,
    expands = 2500,
}

-- D15-WEIGHTS-START
-- Armed-build counts, one row per identical set of movement signatures.
-- `keys` is that set. `n` maps a signature "fx,fz,max,min,slope,wslope" to
-- how many armed builds used it, and `games` is how many sampled games
-- with an armed build those counts come from. A match uses the row its
-- units' signatures cover most (routes.weights_for). A row under
-- routes.games_floor games, or an empty list, falls back inside routes.pick.
routes.weight_rows = {
    {keys = {"2,2,100,-10000,32,255", "2,2,12,-10000,11,255", "2,2,12,-10000,15,255", "2,2,12,-10000,32,255", "3,3,100,-10000,15,30", "3,3,10000,-10000,12,255", "3,3,10000,15,255,255", "3,3,12,-10000,15,255", "3,3,16,-10000,255,255", "3,3,23,-10000,15,255", "4,4,10000,-10000,12,255", "4,4,10000,3,255,255", "5,5,10000,3,255,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,30,255,255", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255", "9,9,0,-10000,10,255"}, games = 3, n = {["2,2,12,-10000,15,255"] = 6625, ["3,3,10000,-10000,12,255"] = 67, ["3,3,12,-10000,15,255"] = 5565, ["3,3,23,-10000,15,255"] = 208, ["4,4,10000,3,255,255"] = 1084}},
    {keys = {"10,10,0,-10000,10,255", "10,10,10000,30,255,255", "10,10,255,30,255,255", "11,11,10000,-10000,15,255", "11,11,10000,-40,16,255", "11,11,10000,15,255,255", "11,11,23,-10000,16,255", "11,11,255,-10000,255,255", "13,13,10000,15,255,255", "13,13,23,-10000,15,32", "17,17,10000,15,255,255", "17,18,0,-10000,10,255", "18,18,0,-10000,10,255", "18,18,10000,30,255,255", "18,18,10000,31,255,255", "18,18,255,30,255,255", "2,2,23,-10000,15,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "2,2,255,-10000,32,32", "24,24,0,-10000,10,255", "24,24,10000,30,255,255", "3,3,10000,-10000,15,255", "3,3,10000,10,255,255", "3,3,23,-10000,15,255", "3,3,255,-10000,16,32", "3,3,255,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,16,255", "5,5,10000,-10000,15,255", "5,5,23,-10000,16,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "6,6,23,-10000,16,255", "6,6,255,-10000,16,32", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,-10000,15,255", "7,7,10000,-40,16,255", "7,7,10000,15,255,255", "7,7,10000,30,255,255", "7,7,23,-10000,16,255", "7,7,255,-10000,16,32", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255"}, games = 103, n = {["11,11,10000,-10000,15,255"] = 51, ["11,11,10000,-40,16,255"] = 6, ["11,11,10000,15,255,255"] = 154, ["11,11,23,-10000,16,255"] = 35, ["11,11,255,-10000,255,255"] = 43, ["13,13,10000,15,255,255"] = 77, ["13,13,23,-10000,15,32"] = 84, ["17,17,10000,15,255,255"] = 40, ["2,2,23,-10000,15,255"] = 47964, ["2,2,23,-10000,255,255"] = 375, ["2,2,23,-10000,32,255"] = 11233, ["2,2,255,-10000,32,32"] = 119, ["3,3,10000,-10000,15,255"] = 4974, ["3,3,10000,10,255,255"] = 663, ["3,3,23,-10000,15,255"] = 32953, ["3,3,255,-10000,16,32"] = 1100, ["3,3,255,-10000,255,255"] = 33, ["4,4,10000,-10000,15,255"] = 1462, ["4,4,10000,3,255,255"] = 3545, ["4,4,23,-10000,16,255"] = 6783, ["5,5,10000,-10000,15,255"] = 502, ["5,5,23,-10000,16,255"] = 447, ["6,6,10000,15,255,255"] = 174, ["6,6,10000,3,255,255"] = 118, ["6,6,23,-10000,16,255"] = 30, ["6,6,255,-10000,16,32"] = 327, ["7,7,10000,-10000,15,255"] = 71, ["7,7,10000,-40,16,255"] = 23, ["7,7,10000,15,255,255"] = 102, ["7,7,23,-10000,16,255"] = 212, ["7,7,255,-10000,16,32"] = 182}},
    {keys = {"10,10,0,-10000,10,255", "10,10,10000,30,255,255", "11,11,10000,-10000,15,255", "11,11,10000,-40,16,255", "11,11,10000,15,255,255", "11,11,23,-10000,16,255", "13,13,10000,15,255,255", "13,13,255,-10000,15,32", "17,17,10000,15,255,255", "17,18,0,-10000,10,255", "18,18,0,-10000,10,255", "18,18,10000,30,255,255", "18,18,10000,31,255,255", "18,18,255,30,255,255", "2,2,23,-10000,15,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "2,2,255,-10000,32,32", "24,24,0,-10000,10,255", "24,24,10000,30,255,255", "3,3,10000,-10000,15,255", "3,3,10000,10,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,32,255", "3,3,255,-10000,16,32", "3,3,255,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,16,255", "5,5,10000,-10000,15,255", "5,5,23,-10000,16,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "6,6,255,-10000,16,32", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,30,255,255", "7,7,255,-10000,16,32", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,-10000,15,255", "8,8,10000,-40,16,255", "8,8,10000,15,255,255", "8,8,10000,3,255,255", "8,8,10000,30,255,255", "8,8,23,-10000,16,255"}, games = 0, n = {}},
    {keys = {"10,10,0,-10000,10,255", "10,10,10000,30,255,255", "10,10,255,30,255,255", "11,11,10000,-10000,15,255", "11,11,10000,-40,16,255", "11,11,10000,15,255,255", "11,11,23,-10000,16,255", "13,13,10000,15,255,255", "13,13,255,-10000,15,32", "17,17,10000,15,255,255", "17,18,0,-10000,10,255", "18,18,0,-10000,10,255", "18,18,10000,30,255,255", "18,18,10000,31,255,255", "18,18,255,30,255,255", "2,2,23,-10000,15,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "2,2,255,-10000,32,32", "24,24,0,-10000,10,255", "24,24,10000,30,255,255", "3,3,10000,-10000,15,255", "3,3,10000,10,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,32,255", "3,3,255,-10000,16,32", "3,3,255,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,16,255", "5,5,10000,-10000,15,255", "5,5,23,-10000,16,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "6,6,255,-10000,16,32", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,30,255,255", "7,7,255,-10000,16,32", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,-10000,15,255", "8,8,10000,-40,16,255", "8,8,10000,15,255,255", "8,8,10000,3,255,255", "8,8,10000,30,255,255", "8,8,23,-10000,16,255"}, games = 0, n = {}},
    {keys = {"10,10,0,-10000,10,255", "10,10,10000,30,255,255", "10,10,255,30,255,255", "11,11,10000,-10000,15,255", "11,11,10000,-40,16,255", "11,11,10000,15,255,255", "11,11,23,-10000,16,255", "13,13,10000,15,255,255", "13,13,255,-10000,15,32", "17,17,10000,15,255,255", "17,18,0,-10000,10,255", "18,18,0,-10000,10,255", "18,18,10000,30,255,255", "18,18,10000,31,255,255", "18,18,255,30,255,255", "2,2,23,-10000,15,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "2,2,255,-10000,32,32", "24,24,0,-10000,10,255", "24,24,10000,30,255,255", "3,3,10000,-10000,15,255", "3,3,10000,10,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,32,255", "3,3,255,-10000,16,32", "3,3,255,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,16,255", "5,5,10000,-10000,15,255", "5,5,23,-10000,16,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "6,6,255,-10000,16,32", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,30,255,255", "7,7,255,-10000,16,32", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,-10000,15,255", "8,8,10000,-40,16,255", "8,8,10000,3,255,255", "8,8,10000,30,255,255", "8,8,23,-10000,16,255"}, games = 130, n = {["11,11,10000,-10000,15,255"] = 1, ["11,11,10000,-40,16,255"] = 2, ["11,11,10000,15,255,255"] = 3, ["11,11,23,-10000,16,255"] = 6, ["13,13,10000,15,255,255"] = 4, ["13,13,255,-10000,15,32"] = 2, ["17,17,10000,15,255,255"] = 2, ["2,2,23,-10000,15,255"] = 61009, ["2,2,23,-10000,255,255"] = 2320, ["2,2,23,-10000,32,255"] = 4154, ["2,2,255,-10000,32,32"] = 30, ["3,3,10000,-10000,15,255"] = 1027, ["3,3,10000,10,255,255"] = 17, ["3,3,23,-10000,15,255"] = 18750, ["3,3,23,-10000,32,255"] = 239, ["3,3,255,-10000,16,32"] = 49, ["3,3,255,-10000,255,255"] = 28, ["4,4,10000,-10000,15,255"] = 160, ["4,4,10000,3,255,255"] = 677, ["4,4,23,-10000,16,255"] = 1906, ["5,5,10000,-10000,15,255"] = 1, ["5,5,23,-10000,16,255"] = 69, ["6,6,10000,15,255,255"] = 7, ["6,6,10000,3,255,255"] = 26, ["6,6,255,-10000,16,32"] = 48, ["7,7,255,-10000,16,32"] = 3, ["8,8,10000,-10000,15,255"] = 5, ["8,8,10000,-40,16,255"] = 3, ["8,8,10000,3,255,255"] = 6, ["8,8,23,-10000,16,255"] = 12}},
    {keys = {"10,10,0,-10000,10,255", "10,10,10000,30,255,255", "10,10,255,30,255,255", "11,11,10000,-10000,15,255", "11,11,10000,-40,16,255", "11,11,10000,15,255,255", "11,11,23,-10000,16,255", "13,13,10000,15,255,255", "13,13,255,-10000,15,32", "17,17,10000,15,255,255", "17,18,0,-10000,10,255", "18,18,0,-10000,10,255", "18,18,10000,30,255,255", "18,18,10000,31,255,255", "18,18,255,30,255,255", "2,2,23,-10000,15,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "2,2,255,-10000,32,32", "24,24,0,-10000,10,255", "24,24,10000,30,255,255", "3,3,10000,-10000,15,255", "3,3,10000,10,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,32,255", "3,3,255,-10000,16,32", "3,3,255,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,16,255", "5,5,10000,-10000,15,255", "5,5,23,-10000,16,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "6,6,23,-10000,16,255", "6,6,255,-10000,16,32", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,-10000,15,255", "7,7,10000,-40,16,255", "7,7,10000,15,255,255", "7,7,10000,30,255,255", "7,7,23,-10000,16,255", "7,7,255,-10000,16,32", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,0,-10000,16,255", "8,8,10000,30,255,255"}, games = 22, n = {["11,11,10000,-40,16,255"] = 2, ["2,2,23,-10000,15,255"] = 11181, ["2,2,23,-10000,255,255"] = 282, ["2,2,23,-10000,32,255"] = 1129, ["2,2,255,-10000,32,32"] = 1, ["3,3,10000,-10000,15,255"] = 38, ["3,3,10000,10,255,255"] = 6, ["3,3,23,-10000,15,255"] = 2513, ["3,3,23,-10000,32,255"] = 3, ["3,3,255,-10000,16,32"] = 9, ["3,3,255,-10000,255,255"] = 59, ["4,4,10000,3,255,255"] = 395, ["4,4,23,-10000,16,255"] = 327, ["5,5,23,-10000,16,255"] = 82, ["6,6,10000,15,255,255"] = 5, ["6,6,10000,3,255,255"] = 96, ["6,6,23,-10000,16,255"] = 1, ["6,6,255,-10000,16,32"] = 23, ["7,7,10000,-40,16,255"] = 1, ["7,7,10000,15,255,255"] = 4}},
    {keys = {"10,10,0,-10000,10,255", "10,10,10000,30,255,255", "10,10,255,30,255,255", "11,11,10000,-10000,15,255", "11,11,10000,-40,16,255", "11,11,10000,15,255,255", "11,11,23,-10000,16,255", "13,13,10000,15,255,255", "13,13,255,-10000,15,32", "17,17,10000,15,255,255", "17,18,0,-10000,10,255", "18,18,0,-10000,10,255", "18,18,10000,30,255,255", "18,18,10000,31,255,255", "18,18,255,30,255,255", "2,2,23,-10000,15,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "2,2,255,-10000,32,32", "24,24,0,-10000,10,255", "24,24,10000,30,255,255", "3,3,10000,-10000,15,255", "3,3,10000,10,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,32,255", "3,3,255,-10000,16,32", "3,3,255,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,16,255", "5,5,10000,-10000,15,255", "5,5,23,-10000,16,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "6,6,23,-10000,16,255", "6,6,255,-10000,16,32", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,-10000,15,255", "7,7,10000,-40,16,255", "7,7,10000,15,255,255", "7,7,10000,30,255,255", "7,7,23,-10000,16,255", "7,7,255,-10000,16,32", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255"}, games = 49, n = {["11,11,23,-10000,16,255"] = 1, ["13,13,255,-10000,15,32"] = 3, ["2,2,23,-10000,15,255"] = 24312, ["2,2,23,-10000,255,255"] = 124, ["2,2,23,-10000,32,255"] = 1258, ["2,2,255,-10000,32,32"] = 27, ["3,3,10000,-10000,15,255"] = 965, ["3,3,10000,10,255,255"] = 146, ["3,3,23,-10000,15,255"] = 7916, ["3,3,23,-10000,32,255"] = 107, ["3,3,255,-10000,16,32"] = 123, ["3,3,255,-10000,255,255"] = 6, ["4,4,10000,-10000,15,255"] = 185, ["4,4,10000,3,255,255"] = 566, ["4,4,23,-10000,16,255"] = 637, ["5,5,10000,-10000,15,255"] = 15, ["5,5,23,-10000,16,255"] = 47, ["6,6,10000,15,255,255"] = 97, ["6,6,10000,3,255,255"] = 24, ["6,6,23,-10000,16,255"] = 2, ["6,6,255,-10000,16,32"] = 13, ["7,7,10000,-10000,15,255"] = 4, ["7,7,10000,15,255,255"] = 4, ["7,7,23,-10000,16,255"] = 26}},
    {keys = {"10,10,0,-10000,10,255", "10,10,10000,30,255,255", "10,10,255,30,255,255", "11,11,10000,-10000,15,255", "11,11,10000,-40,16,255", "11,11,10000,15,255,255", "11,11,23,-10000,16,255", "13,13,10000,15,255,255", "13,13,255,-10000,15,32", "17,17,10000,15,255,255", "17,18,0,-10000,10,255", "18,18,0,-10000,10,255", "18,18,10000,30,255,255", "18,18,10000,31,255,255", "18,18,255,30,255,255", "2,2,23,-10000,15,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "2,2,255,-10000,32,32", "3,3,10000,-10000,15,255", "3,3,10000,10,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,32,255", "3,3,255,-10000,16,32", "3,3,255,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,16,255", "5,5,10000,-10000,15,255", "5,5,23,-10000,16,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "6,6,23,-10000,16,255", "6,6,255,-10000,16,32", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,-10000,15,255", "7,7,10000,-40,16,255", "7,7,10000,15,255,255", "7,7,10000,30,255,255", "7,7,23,-10000,16,255", "7,7,255,-10000,16,32", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255"}, games = 49, n = {["11,11,10000,-10000,15,255"] = 1, ["2,2,23,-10000,15,255"] = 22183, ["2,2,23,-10000,255,255"] = 473, ["2,2,23,-10000,32,255"] = 2369, ["2,2,255,-10000,32,32"] = 11, ["3,3,10000,-10000,15,255"] = 374, ["3,3,10000,10,255,255"] = 10, ["3,3,23,-10000,15,255"] = 8065, ["3,3,23,-10000,32,255"] = 376, ["3,3,255,-10000,16,32"] = 30, ["4,4,10000,-10000,15,255"] = 44, ["4,4,10000,3,255,255"] = 88, ["4,4,23,-10000,16,255"] = 987, ["5,5,10000,-10000,15,255"] = 3, ["5,5,23,-10000,16,255"] = 24, ["6,6,23,-10000,16,255"] = 4, ["6,6,255,-10000,16,32"] = 22}},
    {keys = {"10,10,0,-10000,10,255", "10,10,10000,30,255,255", "10,10,255,30,255,255", "11,11,10000,-10000,15,255", "11,11,10000,-40,16,255", "11,11,10000,15,255,255", "11,11,23,-10000,16,255", "11,11,255,-10000,255,255", "13,13,10000,15,255,255", "13,13,23,-10000,15,32", "17,17,10000,15,255,255", "17,18,0,-10000,10,255", "18,18,0,-10000,10,255", "18,18,10000,30,255,255", "18,18,10000,31,255,255", "18,18,255,30,255,255", "2,2,23,-10000,15,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "2,2,255,-10000,32,32", "24,24,0,-10000,10,255", "24,24,10000,30,255,255", "3,3,10000,-10000,15,255", "3,3,10000,10,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,32,255", "3,3,255,-10000,16,32", "3,3,255,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,16,255", "5,5,10000,-10000,15,255", "5,5,23,-10000,16,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "6,6,23,-10000,16,255", "6,6,255,-10000,16,32", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,-10000,15,255", "7,7,10000,-40,16,255", "7,7,10000,15,255,255", "7,7,10000,30,255,255", "7,7,23,-10000,16,255", "7,7,255,-10000,16,32", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255"}, games = 50, n = {["11,11,10000,-10000,15,255"] = 7, ["11,11,10000,15,255,255"] = 2, ["11,11,23,-10000,16,255"] = 1, ["11,11,255,-10000,255,255"] = 28, ["13,13,10000,15,255,255"] = 3, ["13,13,23,-10000,15,32"] = 8, ["2,2,23,-10000,15,255"] = 19927, ["2,2,23,-10000,255,255"] = 19, ["2,2,23,-10000,32,255"] = 1690, ["2,2,255,-10000,32,32"] = 24, ["3,3,10000,-10000,15,255"] = 1450, ["3,3,10000,10,255,255"] = 103, ["3,3,23,-10000,15,255"] = 8824, ["3,3,23,-10000,32,255"] = 96, ["3,3,255,-10000,16,32"] = 102, ["3,3,255,-10000,255,255"] = 1, ["4,4,10000,-10000,15,255"] = 189, ["4,4,10000,3,255,255"] = 491, ["4,4,23,-10000,16,255"] = 678, ["5,5,10000,-10000,15,255"] = 45, ["5,5,23,-10000,16,255"] = 98, ["6,6,10000,15,255,255"] = 26, ["6,6,10000,3,255,255"] = 27, ["6,6,23,-10000,16,255"] = 4, ["6,6,255,-10000,16,32"] = 35, ["7,7,10000,-10000,15,255"] = 6, ["7,7,10000,15,255,255"] = 14, ["7,7,23,-10000,16,255"] = 11, ["7,7,255,-10000,16,32"] = 45}},
    {keys = {"2,2,100,-10000,32,255", "2,2,23,-10000,11,255", "2,2,23,-10000,15,255", "2,2,23,-10000,18,255", "2,2,23,-10000,32,255", "3,3,100,-10000,15,30", "3,3,10000,-10000,15,255", "3,3,10000,15,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,15,255", "5,5,10000,3,255,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,30,255,255", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255", "9,9,0,-10000,10,255"}, games = 0, n = {}},
    {keys = {"2,2,100,-10000,32,255", "2,2,23,-10000,15,255", "2,2,23,-10000,18,255", "2,2,23,-10000,32,255", "3,3,100,-10000,15,30", "3,3,10000,-10000,15,255", "3,3,10000,15,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,3,255,255", "4,4,23,-10000,15,255", "5,5,10000,3,255,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,30,255,255", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255", "9,9,0,-10000,10,255"}, games = 95, n = {["2,2,100,-10000,32,255"] = 129, ["2,2,23,-10000,15,255"] = 32533, ["2,2,23,-10000,32,255"] = 1584, ["3,3,100,-10000,15,30"] = 2161, ["3,3,10000,-10000,15,255"] = 9732, ["3,3,10000,15,255,255"] = 537, ["3,3,23,-10000,15,255"] = 11336, ["3,3,23,-10000,255,255"] = 87, ["4,4,10000,3,255,255"] = 16888, ["4,4,23,-10000,15,255"] = 40, ["5,5,10000,3,255,255"] = 252, ["6,6,10000,15,255,255"] = 576}},
    {keys = {"2,2,100,-10000,32,255", "2,2,23,-10000,15,255", "2,2,23,-10000,18,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "3,3,100,-10000,15,30", "3,3,10000,-10000,15,255", "3,3,10000,15,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,15,255,255", "4,4,10000,3,255,255", "4,4,23,-10000,15,255", "5,5,10000,3,255,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,30,255,255", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255", "9,9,0,-10000,10,255"}, games = 50, n = {["2,2,100,-10000,32,255"] = 57, ["2,2,23,-10000,15,255"] = 36083, ["2,2,23,-10000,32,255"] = 1199, ["3,3,100,-10000,15,30"] = 71, ["3,3,10000,-10000,15,255"] = 9717, ["3,3,10000,15,255,255"] = 646, ["3,3,23,-10000,15,255"] = 9765, ["4,4,10000,3,255,255"] = 9522, ["4,4,23,-10000,15,255"] = 26, ["5,5,10000,3,255,255"] = 232, ["6,6,10000,15,255,255"] = 619}},
    {keys = {"2,2,100,-10000,15,30", "2,2,100,-10000,32,255", "2,2,23,-10000,15,255", "2,2,23,-10000,18,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "3,3,100,-10000,15,30", "3,3,10000,-10000,15,255", "3,3,10000,15,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,15,255,255", "4,4,10000,3,255,255", "4,4,23,-10000,15,255", "5,5,10000,3,255,255", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,30,255,255", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255", "9,9,0,-10000,10,255"}, games = 49, n = {["2,2,100,-10000,32,255"] = 8, ["2,2,23,-10000,15,255"] = 16132, ["2,2,23,-10000,255,255"] = 156, ["2,2,23,-10000,32,255"] = 633, ["3,3,100,-10000,15,30"] = 219, ["3,3,10000,-10000,15,255"] = 10814, ["3,3,10000,15,255,255"] = 576, ["3,3,23,-10000,15,255"] = 3927, ["4,4,10000,3,255,255"] = 9573, ["4,4,23,-10000,15,255"] = 6, ["5,5,10000,3,255,255"] = 122, ["6,6,10000,15,255,255"] = 175}},
    {keys = {"2,2,100,-10000,15,30", "2,2,100,-10000,32,255", "2,2,23,-10000,15,255", "2,2,23,-10000,18,255", "2,2,23,-10000,255,255", "2,2,23,-10000,32,255", "3,3,100,-10000,15,30", "3,3,10000,-10000,15,255", "3,3,10000,15,255,255", "3,3,23,-10000,15,255", "3,3,23,-10000,255,255", "4,4,10000,-10000,15,255", "4,4,10000,15,255,255", "4,4,10000,3,255,255", "4,4,255,-10000,18,30", "5,5,10000,3,255,255", "5,5,255,-10000,15,30", "5,6,0,-10000,10,255", "6,6,0,-10000,10,255", "6,6,10000,15,255,255", "6,6,10000,3,255,255", "7,6,0,-10000,10,255", "7,7,0,-10000,10,255", "7,7,10000,30,255,255", "8,6,0,-10000,10,255", "8,7,0,-10000,10,255", "8,8,10000,30,255,255", "9,7,0,-10000,10,255", "9,9,0,-10000,10,255"}, games = 48, n = {["2,2,100,-10000,32,255"] = 15, ["2,2,23,-10000,15,255"] = 7745, ["2,2,23,-10000,32,255"] = 64, ["3,3,10000,-10000,15,255"] = 5291, ["3,3,10000,15,255,255"] = 120, ["3,3,23,-10000,15,255"] = 1044, ["4,4,10000,3,255,255"] = 8308, ["5,5,10000,3,255,255"] = 127, ["6,6,10000,15,255,255"] = 56}},
}
-- D15-WEIGHTS-END

local FAMILY = {"land", "steep", "hover", "ship", "amphibious"}
local COPY_CELLS = 4000
local DX = {0, -1, -1, -1, 0, 1, 1, 1}
local DZ = {-1, -1, 0, 1, 1, 1, 0, -1}
local STEP = {16, 22, 16, 22, 16, 22, 16, 22}
local MOD = 53

local function whole(value)
    if type(value) ~= "number" then
        return 0
    end
    if value >= 0 then
        return math.floor(value)
    end
    return -math.floor(-value)
end

-- Family from the class's numbers. A flying class is not a ground family.
-- The bands are the gaps in the package tables: ships sit in water, hovers
-- cross deep water and land, amphibious wades past a land unit, kbots take
-- the steeper slope, and land is the shallow gentle remainder. `steep` is
-- the slope band. Most kbots sit in `land`.
function routes.family_of(cls)
    local fx = whole(cls.footprint_x)
    local fz = whole(cls.footprint_z)
    local max_wd = whole(cls.max_water_depth)
    local min_wd = whole(cls.min_water_depth)
    local slope = whole(cls.max_slope)
    if fx <= 0 or fz <= 0 then
        return nil
    end
    if min_wd > 0 and max_wd >= min_wd then
        return "ship"
    end
    if max_wd >= 1000 and min_wd <= 0 then
        return "hover"
    end
    if min_wd > 0 then
        return nil
    end
    if max_wd >= 80 and max_wd < 1000 then
        return "amphibious"
    end
    if slope >= 25 then
        return "steep"
    end
    if max_wd <= 40 and slope <= 24 then
        return "land"
    end
    return nil
end

local function sig_key(cls)
    return string.format(
        "%d,%d,%d,%d,%d,%d",
        whole(cls.footprint_x), whole(cls.footprint_z),
        whole(cls.max_water_depth), whole(cls.min_water_depth),
        whole(cls.max_slope), whole(cls.max_water_slope)
    )
end

-- Smaller footprint, then deeper water, then shallower draft, then steeper:
-- the fallback order when no builds were counted.
local function more_permissive(a, b)
    local area_a = whole(a.footprint_x) * whole(a.footprint_z)
    local area_b = whole(b.footprint_x) * whole(b.footprint_z)
    if area_a ~= area_b then
        return area_a < area_b
    end
    local deep_a = whole(a.max_water_depth)
    local deep_b = whole(b.max_water_depth)
    if deep_a ~= deep_b then
        return deep_a > deep_b
    end
    local draft_a = whole(a.min_water_depth)
    local draft_b = whole(b.min_water_depth)
    if draft_a ~= draft_b then
        return draft_a < draft_b
    end
    return whole(a.max_slope) > whole(b.max_slope)
end

-- True when `a` goes everywhere `b` goes: a footprint no larger, water at
-- least as deep, a draft no deeper and a slope at least as steep, and more
-- in one of them. A 3x3 hull that needs 10 deep and a 4x4 hull that needs 3
-- are not ordered: neither goes everywhere the other does.
local function dominates(a, b)
    local area_a = whole(a.footprint_x) * whole(a.footprint_z)
    local area_b = whole(b.footprint_x) * whole(b.footprint_z)
    local deep_a, deep_b = whole(a.max_water_depth), whole(b.max_water_depth)
    local draft_a, draft_b = whole(a.min_water_depth), whole(b.min_water_depth)
    local slope_a, slope_b = whole(a.max_slope), whole(b.max_slope)
    if area_a > area_b or deep_a < deep_b or draft_a > draft_b or slope_a < slope_b then
        return false
    end
    return area_a < area_b or deep_a > deep_b or draft_a < draft_b or slope_a > slope_b
end
routes.dominates = dominates

-- More builds, then the lower slope, then shallower water, then a smaller footprint.
local function ranks_above(a, count_a, b, count_b)
    if count_a ~= count_b then
        return count_a > count_b
    end
    local slope_a = whole(a.max_slope)
    local slope_b = whole(b.max_slope)
    if slope_a ~= slope_b then
        return slope_a < slope_b
    end
    local water_a = whole(a.max_water_depth)
    local water_b = whole(b.max_water_depth)
    if water_a ~= water_b then
        return water_a < water_b
    end
    local area_a = whole(a.footprint_x) * whole(a.footprint_z)
    local area_b = whole(b.footprint_x) * whole(b.footprint_z)
    return area_a < area_b
end

-- Steep with no recorded builds keeps the lower slope, so a slope-32 class
-- beats a spider at 255. Every other family keeps the more permissive class.
local function lower_slope(a, b)
    local slope_a = whole(a.max_slope)
    local slope_b = whole(b.max_slope)
    if slope_a ~= slope_b then
        return slope_a < slope_b
    end
    return whole(a.max_water_depth) < whole(b.max_water_depth)
end

-- The weight row for this match. With the match's unit signatures (`unit_keys`,
-- from `units`), the row whose keys they cover most, then the one with the
-- fewest keys they lack: two versions that load the same movement classes
-- but not the same units are told apart. Without them, the classes' own
-- signatures. A row counted from fewer than `routes.games_floor` games keeps
-- no counts, and the pick falls back to the match's type counts.
function routes.weights_for(classes, unit_keys)
    local present = {}
    if unit_keys ~= nil and #unit_keys > 0 then
        for index = 1, #unit_keys do
            present[unit_keys[index]] = true
        end
    else
        for index = 1, #classes do
            present[sig_key(classes[index])] = true
        end
    end
    local best = nil
    local best_hit = 0
    local best_extra = 0
    local rows = routes.weight_rows or {}
    for index = 1, #rows do
        local row = rows[index]
        local hit = 0
        local extra = 0
        local keys = row.keys or {}
        for key_index = 1, #keys do
            if present[keys[key_index]] then
                hit = hit + 1
            else
                extra = extra + 1
            end
        end
        if hit > 0 and (best == nil or hit > best_hit or (hit == best_hit and extra < best_extra)) then
            best = row
            best_hit = hit
            best_extra = extra
        end
    end
    if best == nil then
        return nil
    end
    if (best.games or 0) < (routes.games_floor or 0) then
        return nil
    end
    return best.n
end

-- Same rule as the offline table. The most armed builds win. When the second
-- signature has at least a tenth of the family's builds and goes everywhere
-- the first goes (`dominates`), it is the one that is gridded. Counts are
-- keyed by the numbers, and the row is the one this match's units match.
-- With no row (or one under the game floor), `type_counts`, how many of the
-- match's unit types have each signature, choose as the offline table's
-- fallback does: the most types, with no 10% step.
function routes.pick(classes, unit_keys, type_counts)
    local counts = routes.weights_for(classes, unit_keys)
    local by_types = false
    if counts == nil and type_counts ~= nil then
        counts = type_counts
        by_types = true
    end
    local grouped = {}
    for index = 1, #classes do
        local cls = classes[index]
        local family = routes.family_of(cls)
        if family ~= nil then
            local list = grouped[family]
            if list == nil then
                list = {}
                grouped[family] = list
            end
            list[#list + 1] = cls
        end
    end
    local best = {}
    for family, list in pairs(grouped) do
        local total = 0
        local weighted = {}
        if counts ~= nil then
            for index = 1, #list do
                local n = counts[sig_key(list[index])] or 0
                weighted[index] = n
                total = total + n
            end
        end
        local chosen = nil
        if total == 0 then
            for index = 1, #list do
                local cls = list[index]
                if chosen == nil then
                    chosen = cls
                elseif family == "steep" then
                    if lower_slope(cls, chosen) then
                        chosen = cls
                    end
                elseif more_permissive(cls, chosen) then
                    chosen = cls
                end
            end
        else
            local first = 1
            local second = nil
            for index = 2, #list do
                if ranks_above(list[index], weighted[index], list[first], weighted[first]) then
                    second = first
                    first = index
                elseif second == nil or ranks_above(list[index], weighted[index], list[second], weighted[second]) then
                    second = index
                end
            end
            chosen = list[first]
            if not by_types and second ~= nil and weighted[second] * 10 >= total then
                if dominates(list[second], chosen) then
                    chosen = list[second]
                end
            end
        end
        best[family] = chosen
    end
    return best
end

-- reach.cpp anchor_cell. World pixels, footprint in cells, half a cell is
-- 8 pixels. The shift is the engine's 16.16 arithmetic, so a large
-- footprint can land on the cell before the marker.
function routes.cell_of(pos, span, size)
    if size == 0 or span == 0 or pos < 0 then
        return 0
    end
    local column = math.floor((pos * size) / span)
    if column >= size then
        column = size - 1
    end
    if column < 0 then
        column = 0
    end
    while column + 1 < size and math.floor(((column + 1) * span) / size) <= pos do
        column = column + 1
    end
    while column > 0 and math.floor((column * span) / size) > pos do
        column = column - 1
    end
    return column
end

function routes.anchor(pixel, footprint)
    local value = (whole(pixel) * 65536 - whole(footprint) * 524288 + 524288) % 4294967296
    local high = math.floor(value / 1048576)
    if value >= 2147483648 then
        high = (high + 4293918720) % 4294967296
    end
    if high >= 2147483648 then
        high = high - 4294967296
    end
    return high
end

function routes.configure(spec)
    if spec.water_max ~= nil then
        routes.water_max = spec.water_max
    end
    if spec.shortcut ~= nil then
        routes.shortcut = spec.shortcut
    end
    if spec.flank ~= nil then
        routes.flank = spec.flank
    end
    if spec.grid ~= nil then
        routes.grid = spec.grid
    end
    if spec.cutoff ~= nil then
        routes.cutoff = spec.cutoff
    end
    if spec.harbour_r ~= nil then
        routes.harbour_r = spec.harbour_r
    end
    if spec.harbour_cap ~= nil then
        routes.harbour_cap = spec.harbour_cap
    end
    if spec.pond_min ~= nil then
        routes.pond_min = spec.pond_min
    end
end

local function ratio_milli(cost, straight_milli)
    if straight_milli <= 0 then
        if cost == 0 then
            return 1000
        end
        return 0
    end
    return math.floor((cost * 1000 * 1000) / (16 * straight_milli))
end

-- One shortest path on a square grid. `pass` is 0 blocked, otherwise open.
-- `water` is 0..1000, the share of the coarse cell that is under sea, or
-- nil. Returns ok, cost, water milli, narrow, straight milli.
function routes.search(pass, water, size, x0, z0, x1, z1)
    if x0 < 0 or z0 < 0 or x1 < 0 or z1 < 0 or x0 >= size or z0 >= size or x1 >= size or z1 >= size then
        return false, 0, 0, 0, 0
    end
    local function at(x, z)
        return z * size + x + 1
    end
    if (pass[at(x0, z0)] or 0) < 1 or (pass[at(x1, z1)] or 0) < 1 then
        return false, 0, 0, 0, 0
    end
    local straight = math.floor(math.sqrt((x0 - x1) * (x0 - x1) + (z0 - z1) * (z0 - z1)) * 1000 + 0.5)
    if x0 == x1 and z0 == z1 then
        local wet = 0
        if water ~= nil then
            wet = water[at(x0, z0)] or 0
        end
        return true, 0, wet, 1, 0, {at(x0, z0)}
    end
    local dist = {}
    local parent = {}
    -- One link per insertion. A cell's only link would be overwritten when a
    -- cheaper path is found, and the bucket chain would lose the cells after it.
    local en_node = {}
    local en_next = {}
    local nentry = 0
    local head = {}
    for bucket = 1, MOD do
        head[bucket] = 0
    end
    local function insert(node, travelled_at)
        nentry = nentry + 1
        local bucket = (travelled_at % MOD) + 1
        en_node[nentry] = node
        en_next[nentry] = head[bucket]
        head[bucket] = nentry
    end
    local start = at(x0, z0)
    local goal = at(x1, z1)
    dist[start] = 0
    insert(start, 0)
    local pending = 1
    local travelled = 0
    local limit = size * size * 52 + 8
    while pending > 0 and travelled <= limit do
        local bucket = (travelled % MOD) + 1
        local entry = head[bucket]
        head[bucket] = 0
        while entry ~= 0 and entry ~= nil do
            pending = pending - 1
            local follow = en_next[entry]
            local node = en_node[entry]
            if dist[node] == travelled then
                if node == goal then
                    return routes.finish(parent, water, pass, size, goal, start, travelled, straight)
                end
                local z = math.floor((node - 1) / size)
                local x = node - 1 - z * size
                for dir = 1, 8 do
                    local nx = x + DX[dir]
                    local nz = z + DZ[dir]
                    if nx >= 0 and nz >= 0 and nx < size and nz < size then
                        local nidx = at(nx, nz)
                        local cls = pass[nidx] or 0
                        if cls >= 1 then
                            local extra = 0
                            if cls == 1 then
                                extra = 30
                            end
                            local nd = travelled + STEP[dir] + extra
                            local have = dist[nidx]
                            if have == nil or nd < have then
                                dist[nidx] = nd
                                parent[nidx] = node
                                insert(nidx, nd)
                                pending = pending + 1
                            end
                        end
                    end
                end
            end
            entry = follow
        end
        travelled = travelled + 1
    end
    return false, 0, 0, 0, straight
end

function routes.finish(parent, water, pass, size, goal, start, cost, straight)
    local path = {}
    local guard = 0
    local node = goal
    while node ~= nil and guard <= size * size do
        path[#path + 1] = node
        if node == start then
            break
        end
        node = parent[node]
        guard = guard + 1
    end
    if node ~= start then
        return false, 0, 0, 0, straight
    end
    local wet = 0
    local count = #path
    if water ~= nil then
        for index = 1, count do
            wet = wet + (water[path[index]] or 0)
        end
        if count > 0 then
            wet = math.floor(wet / count)
        end
    end
    local narrow = count
    if count >= 2 then
        narrow = nil
        for index = count, 2, -1 do
            local a = path[index]
            local b = path[index - 1]
            local az = math.floor((a - 1) / size)
            local ax = a - 1 - az * size
            local bz = math.floor((b - 1) / size)
            local bx = b - 1 - bz * size
            local width = routes.corridor(pass, size, bx, bz, bx - ax, bz - az)
            if narrow == nil or width < narrow then
                narrow = width
            end
        end
    end
    if narrow == nil then
        narrow = 1
    end
    return true, cost, wet, narrow, straight, path
end

function routes.corridor(pass, size, x, z, step_x, step_z)
    local px = -step_z
    local pz = step_x
    if px == 0 and pz == 0 then
        return 1
    end
    local function open(cx, cz)
        if cx < 0 or cz < 0 or cx >= size or cz >= size then
            return false
        end
        return (pass[cz * size + cx + 1] or 0) >= 1
    end
    local width = 1
    for _, sign in ipairs({-1, 1}) do
        local s = 1
        while s <= size do
            if not open(x + px * sign * s, z + pz * sign * s) then
                break
            end
            width = width + 1
            s = s + 1
        end
    end
    return width
end

function routes.pair_class(pair)
    local ratio = pair.ship_ratio
    local overlap = pair.overlap
    local sea = pair.sea_ok or pair.ship
    if pair.land then
        local shortcut = sea and ratio ~= nil and ratio <= routes.shortcut
        local flank = sea and overlap ~= nil and overlap <= routes.flank
        local wet = sea and (pair.water or 0) > routes.water_max
        if shortcut or flank or wet then
            return "land-sea"
        end
        return "land"
    end
    if pair.hover or sea then
        if pair.land_stand_i and pair.land_stand_j then
            return "islands"
        end
        if sea and not pair.land_stand_i and not pair.land_stand_j then
            return "sea"
        end
        return "islands"
    end
    if pair.steep or pair.amphibious then
        return "steep"
    end
    return "air"
end

local CLASS_ORDER = {"land-sea", "land", "islands", "sea", "steep"}

-- Air when most pairs are air, including a map that still has a few connected
-- pairs, and when no surface family connects any pair. A tie with a surface
-- class takes the surface class.
function routes.map_class(labels)
    if #labels == 0 then
        return "air"
    end
    local counts = {}
    local surface = 0
    for index = 1, #labels do
        local label = labels[index]
        counts[label] = (counts[label] or 0) + 1
        if label ~= "air" then
            surface = surface + 1
        end
    end
    if surface == 0 then
        return "air"
    end
    local best = 0
    for _, count in pairs(counts) do
        if count > best then
            best = count
        end
    end
    for index = 1, #CLASS_ORDER do
        local name = CLASS_ORDER[index]
        if counts[name] == best then
            return name
        end
    end
    return "air"
end

-- When every pair is land-connected, one shortcut or a sea on half the pairs
-- makes the map land-sea. One cut-off pair leaves the majority in place.
function routes.rollup(labels, shortcuts)
    local base = routes.map_class(labels)
    if #labels == 0 then
        return base
    end
    local landish = 0
    local sea_n = 0
    for index = 1, #labels do
        if labels[index] == "land" or labels[index] == "land-sea" then
            landish = landish + 1
        end
        if labels[index] == "land-sea" then
            sea_n = sea_n + 1
        end
    end
    if landish ~= #labels then
        return base
    end
    local any_short = false
    for index = 1, #(shortcuts or {}) do
        if shortcuts[index] then
            any_short = true
        end
    end
    if any_short or sea_n * 2 >= landish then
        return "land-sea"
    end
    return "land"
end

local function straight_milli(x0, z0, x1, z1)
    return math.floor(math.sqrt((x0 - x1) * (x0 - x1) + (z0 - z1) * (z0 - z1)) * 1000 + 0.5)
end

-- Per start: can each family reach the nearest other start, the route
-- ratio (milli, 1000 is a straight clear run) and the water on that route.
-- The map class is every pair, not only the nearest.
function routes.columns(passes, water, size, starts, footprints)
    local seats = {}
    local labels = {}
    local shortcuts = {}
    local pair_n = 0
    local function place(start, fp)
        if passes.cells then
            return start.cx, start.cz
        end
        local span_x = passes.span_x or (size * 16)
        local span_z = passes.span_z or (size * 16)
        local function bin(pixel, footprint, span)
            local cell = routes.anchor(pixel, footprint)
            if cell < 0 then
                return -1
            end
            local pos = cell * 16 + 8
            if span <= 0 then
                return 0
            end
            return routes.cell_of(pos, span, size)
        end
        return bin(start.x, fp.fx, span_x), bin(start.z, fp.fz, span_z)
    end
    for i = 1, #starts do
        local nearest = nil
        local best = nil
        for j = 1, #starts do
            if j ~= i then
                local dx = starts[i].x - starts[j].x
                local dz = starts[i].z - starts[j].z
                local dist = dx * dx + dz * dz
                if best == nil or dist < best then
                    best = dist
                    nearest = j
                end
            end
        end
        local row = {index = i}
        for fam = 1, #FAMILY do
            local name = FAMILY[fam]
            local mask = passes[name]
            local fp = footprints[name] or {fx = 1, fz = 1}
            if nearest == nil or mask == nil then
                row[name] = {reach = 0, ratio = 0, water = 0}
            else
                local ax, az = place(starts[i], fp)
                local bx, bz = place(starts[nearest], fp)
                local ok, cost, wet, _, straight = routes.search(mask, water, size, ax, az, bx, bz)
                if ok then
                    row[name] = {reach = 1, ratio = ratio_milli(cost, straight), water = wet}
                else
                    row[name] = {reach = 0, ratio = 0, water = 0}
                end
            end
        end
        seats[#seats + 1] = row
    end
    -- Map class from every pair on the land, hover and ship masks.
    for i = 1, #starts - 1 do
        for j = i + 1, #starts do
            pair_n = pair_n + 1
            local pair = {land = false, hover = false, ship = false, water = 0, land_stand_i = false, land_stand_j = false}
            local function run(name)
                local mask = passes[name]
                local fp = footprints[name] or {fx = 1, fz = 1}
                if mask == nil then
                    return false, 0, 0, false, false, nil
                end
                local ax, az = place(starts[i], fp)
                local bx, bz = place(starts[j], fp)
                local function stood(x, z)
                    if x < 0 or z < 0 or x >= size or z >= size then
                        return false
                    end
                    return (mask[z * size + x + 1] or 0) >= 1
                end
                local ok, cost, wet, _, _, path = routes.search(mask, water, size, ax, az, bx, bz)
                return ok, cost, wet, stood(ax, az), stood(bx, bz), path
            end
            local land_ok, land_cost, land_water, stand_i, stand_j, land_path = run("land")
            local hover_ok = run("hover")
            local ship_ok, ship_cost, _, _, _, ship_path = run("ship")
            local steep_ok = run("steep")
            local amph_ok = run("amphibious")
            pair.land = land_ok
            pair.hover = hover_ok
            pair.ship = ship_ok
            pair.sea_ok = ship_ok
            pair.steep = steep_ok
            pair.amphibious = amph_ok
            pair.water = (land_water or 0) / 1000
            pair.land_stand_i = stand_i
            pair.land_stand_j = stand_j
            if land_ok and ship_ok and land_cost > 0 then
                pair.ship_ratio = ship_cost / land_cost
            end
            if land_path ~= nil and ship_path ~= nil and #ship_path > 0 then
                local mark = {}
                for step = 1, #land_path do
                    mark[land_path[step]] = true
                end
                local hits = 0
                for step = 1, #ship_path do
                    if mark[ship_path[step]] then
                        hits = hits + 1
                    end
                end
                pair.overlap = hits / #ship_path
            end
            labels[#labels + 1] = routes.pair_class(pair)
            local ratio = pair.ship_ratio
            shortcuts[#shortcuts + 1] = pair.sea_ok and ratio ~= nil and ratio <= routes.shortcut or false
        end
    end
    return {
        class = routes.rollup(labels, shortcuts),
        pairs = pair_n,
        seats = seats,
    }
end

-- Offline entry. `spec.passes[family]` is a 1-based list of 0/1/3 over the
-- square grid, `spec.water` is milli, `spec.starts` is {x, z} in pixels or,
-- when `spec.cells` is true, {cx, cz} already on the grid.
function routes.solve(spec)
    routes.configure(spec)
    local passes = spec.passes
    passes.cells = spec.cells and true or false
    passes.span_x = spec.span_x
    passes.span_z = spec.span_z
    local footprints = spec.footprints or {}
    return routes.columns(passes, spec.water, spec.size, spec.starts, footprints)
end

-- The live helper. `routes.begin` at match start only records that work
-- has not started; `routes.advance`, once or more a tick, does one slice
-- and returns true when the answer is ready. `options.pairs`, a list of
-- {own = {x, z}, enemy = {x, z}} in world units, asks the same question for
-- every pair instead of the seat and its nearest enemy (the training probe);
-- the answers are `routes.results`, in order.
function routes.begin(options)
    routes.ready = false
    routes.result = nil
    routes.results = nil
    routes.phase = "units"
    routes.work = {}
    routes.options = options or {}
end

-- No enemy start is not an air map. `known` stays 0 and `class` stays empty.
-- A harbour of -1 means none within the cap. 0 means the start stands in
-- ship water.
local function empty_result()
    return {
        known = 0,
        class = "",
        pairs = 0,
        seats = {},
        harbour = -1,
        enemy_harbour = -1,
        sea_shared = 0,
        sea_near = 0,
        sea_ratio = 0,
        land_ratio = 0,
        water = 0,
        reach = {land = 0, steep = 0, hover = 0, ship = 0, amphibious = 0},
    }
end
routes.empty_result = empty_result

-- A fixed userdata answers :floor() and :tonumber(). A plain number is
-- already whole. Anything else is missing, and is not read as zero.
local function fixed_number(value)
    if type(value) == "number" then
        if value >= 0 then
            return math.floor(value)
        end
        return -math.floor(-value)
    end
    if value == nil then
        return nil
    end
    local kind = type(value)
    if kind ~= "userdata" and kind ~= "table" then
        return nil
    end
    if value.floor ~= nil then
        local got = value:floor()
        if type(got) == "number" then
            return got
        end
    end
    if value.tonumber ~= nil then
        local got = value:tonumber()
        if type(got) == "number" then
            if got >= 0 then
                return math.floor(got)
            end
            return -math.floor(-got)
        end
    end
    return nil
end
routes.fixed_number = fixed_number

local function class_name(picked, family)
    if picked == nil then
        return nil
    end
    local cls = picked[family]
    if cls == nil or cls.name == nil or cls.name == "" then
        return nil
    end
    return cls.name
end

local function position(x, z)
    return {x = x, z = z}
end

local function class_fp(picked, family)
    local cls = picked and picked[family]
    if cls == nil then
        return 1, 1
    end
    local fx = fixed_number(cls.footprint_x) or 1
    local fz = fixed_number(cls.footprint_z) or 1
    if fx < 1 then fx = 1 end
    if fz < 1 then fz = 1 end
    return fx, fz
end

-- World position whose anchor is this cell. The cell centre (cx * 16 + 8)
-- anchors one cell off for a footprint of 3, which is the ship signature.
local function standing(cx, cz, fx, fz)
    local function axis(cell, footprint)
        return cell * 16 - (1 - footprint) * 8 + 8
    end
    return {x = axis(cx, fx), z = axis(cz, fz)}
end

-- Cells the route stands on. A turn is a direction change, so each span is
-- one of the eight steps. A span that is not a straight step keeps its ends.
local function route_cells(route, fx, fz)
    local cells = {}
    local seen = {}
    if route == nil or route.points == nil then
        return cells
    end
    local function add(cx, cz)
        local id = cz * 1000003 + cx
        if seen[id] then
            return
        end
        seen[id] = true
        cells[#cells + 1] = {cx, cz}
    end
    local function cell_at(point)
        local x = fixed_number(point.x)
        local z = fixed_number(point.z)
        if x == nil or z == nil then
            return nil
        end
        return routes.anchor(x, fx), routes.anchor(z, fz)
    end
    local prev_x, prev_z = nil, nil
    for index = 1, #route.points do
        local cx, cz = cell_at(route.points[index])
        if cx ~= nil then
            if prev_x ~= nil then
                local dx = cx - prev_x
                local dz = cz - prev_z
                local steps = math.abs(dx)
                if math.abs(dz) > steps then
                    steps = math.abs(dz)
                end
                local straight = steps == 0 or dx == 0 or dz == 0 or math.abs(dx) == math.abs(dz)
                if straight and steps > 0 then
                    local sx = dx > 0 and 1 or (dx < 0 and -1 or 0)
                    local sz = dz > 0 and 1 or (dz < 0 and -1 or 0)
                    for step = 1, steps do
                        add(prev_x + sx * step, prev_z + sz * step)
                    end
                else
                    add(cx, cz)
                end
            else
                add(cx, cz)
            end
            prev_x, prev_z = cx, cz
        end
    end
    return cells
end

-- Nearest ship-open cell within the record cap, in chebyshev rings. The
-- distance goes out to the cap, so a caller applies its own cut.
local function find_harbour(name, x, z)
    local map = game.map
    local cx, cz = map:anchor(name, position(x, z))
    if cx == nil or cz == nil then
        return nil
    end
    local radius = routes.harbour_cap or 48
    for ring = 0, radius do
        for dz = -ring, ring do
            local adz = dz < 0 and -dz or dz
            for dx = -ring, ring do
                local adx = dx < 0 and -dx or dx
                local cheb = adx > adz and adx or adz
                if cheb == ring then
                    local open = map:passable(name, cx + dx, cz + dz)
                    if type(open) == "number" and open >= 1 then
                        return cx + dx, cz + dz, ring
                    end
                end
            end
        end
    end
    return nil
end

-- True when the ship body holds at least the pond floor. The flood stops
-- at that many open cells, so a lake is not walked out to its far shore.
local function is_lake(name, hx, hz)
    local map = game.map
    local floor = routes.pond_min
    if floor <= 1 then
        return true
    end
    local seen = {}
    local stack = {{hx, hz}}
    seen[hz * 1000003 + hx] = true
    local count = 0
    while #stack > 0 and count < floor do
        local cell = table.remove(stack)
        count = count + 1
        local x, z = cell[1], cell[2]
        for dir = 1, 8 do
            local nx = x + DX[dir]
            local nz = z + DZ[dir]
            local id = nz * 1000003 + nx
            if not seen[id] then
                local open = map:passable(name, nx, nz)
                if type(open) == "number" and open >= 1 then
                    seen[id] = true
                    stack[#stack + 1] = {nx, nz}
                end
            end
        end
    end
    return count >= floor
end

local function stood(name, x, z)
    local map = game.map
    local cx, cz = map:anchor(name, position(x, z))
    if cx == nil or cz == nil then
        return false
    end
    local open = map:passable(name, cx, cz)
    return type(open) == "number" and open >= 1
end

-- A unit's movement numbers, as P05 reads them: the class's footprint when
-- the type names a class the map lists, the record's own limits (which hold
-- the class's for such a type). Nil for a type that does not move on the
-- ground or the water.
local function unit_signature(record, footprints)
    if type(record) ~= "table" and type(record) ~= "userdata" then
        return nil
    end
    local canmove = record.canmove
    local canfly = record.canfly
    if canmove == nil or canmove == false or canmove == 0 then
        return nil
    end
    if canfly ~= nil and canfly ~= false and canfly ~= 0 then
        return nil
    end
    local fx = whole(record.footprintx)
    local fz = whole(record.footprintz)
    local class = record.movementclass
    if type(class) == "string" and class ~= "" then
        local found = footprints[string.upper(class)]
        if found ~= nil then
            fx, fz = found[1], found[2]
        end
    end
    local numbers = {
        footprint_x = fx,
        footprint_z = fz,
        max_water_depth = whole(record.maxwaterdepth),
        min_water_depth = whole(record.minwaterdepth),
        max_slope = whole(record.maxslope),
        max_water_slope = whole(record.maxwaterslope),
    }
    if routes.family_of(numbers) == nil then
        return nil
    end
    return sig_key(numbers)
end

local UNITS_PER_SLICE = 200

-- The phases one pair goes through. `pair` holds own, enemy and the picked
-- classes; `cache` keeps a start's harbour, and is shared by the pairs of
-- one probe.
local PAIR_PHASES = {
    "reach-land", "reach-steep", "reach-hover", "reach-ship", "reach-amphibious",
    "harbour-own", "harbour-enemy", "lake-own", "lake-enemy", "sea", "route-ship", "done",
}

local function start_key(point)
    return tostring(point.x) .. ":" .. tostring(point.z)
end

local function harbour_of(cache, ship, point)
    local key = start_key(point)
    local entry = cache.harbour[key]
    if entry == nil then
        entry = {}
        if ship ~= nil then
            local hx, hz, dist = find_harbour(ship, point.x, point.z)
            if hx ~= nil then
                entry = {x = hx, z = hz, dist = dist}
            end
        end
        cache.harbour[key] = entry
    end
    return entry
end

local function lake_of(cache, ship, entry)
    if entry.dist == nil or ship == nil then
        return false
    end
    if entry.lake == nil then
        entry.lake = is_lake(ship, entry.x, entry.z)
    end
    return entry.lake
end

-- One slice of one pair. Returns true when the pair is done.
local function pair_step(pair, cache)
    local map = game.map
    local phase = PAIR_PHASES[pair.step]
    local picked = pair.picked
    local own, enemy = pair.own, pair.enemy
    if string.sub(phase, 1, 6) == "reach-" then
        -- `map:route` reads the terrain the way `map:reachable` does with full
        -- awareness, and needs none: a seat without it would read the ground
        -- it has not seen as open.
        local family = string.sub(phase, 7)
        local name = class_name(picked, family)
        local reached = false
        if name ~= nil then
            local options = nil
            if family == "land" then
                options = {points = true}
            end
            local route = map:route(position(own.x, own.z), position(enemy.x, enemy.z), name, options)
            reached = route ~= nil
            if family == "land" then
                pair.land_route = route
            end
        end
        pair.reach[family] = reached
    elseif phase == "harbour-own" then
        pair.own_h = harbour_of(cache, class_name(picked, "ship"), own)
    elseif phase == "harbour-enemy" then
        pair.enemy_h = harbour_of(cache, class_name(picked, "ship"), enemy)
    elseif phase == "lake-own" then
        pair.own_lake = lake_of(cache, class_name(picked, "ship"), pair.own_h)
    elseif phase == "lake-enemy" then
        pair.enemy_lake = lake_of(cache, class_name(picked, "ship"), pair.enemy_h)
    elseif phase == "sea" then
        -- One ship body at the cap: both harbours within the search, both on
        -- a body of at least the pond floor, joined by a ship route.
        local ship = class_name(picked, "ship")
        pair.sea_shared = false
        if ship ~= nil and pair.own_h.dist ~= nil and pair.enemy_h.dist ~= nil and pair.own_lake and pair.enemy_lake then
            local fx, fz = class_fp(picked, "ship")
            local route = map:route(
                standing(pair.own_h.x, pair.own_h.z, fx, fz),
                standing(pair.enemy_h.x, pair.enemy_h.z, fx, fz),
                ship,
                {points = true}
            )
            pair.sea_shared = route ~= nil
            pair.ship_route = route
        end
    elseif phase == "route-ship" then
        -- Nothing left to ask: the ship route came with the body check.
    end
    pair.step = pair.step + 1
    return PAIR_PHASES[pair.step] == "done"
end

-- The answer for one finished pair.
local function pair_result(pair)
    local map = game.map
    local picked = pair.picked
    local land_name = class_name(picked, "land")
    local harbour = pair.own_h.dist or -1
    local enemy_harbour = pair.enemy_h.dist or -1
    local sea_near = pair.sea_shared and harbour <= routes.harbour_r and enemy_harbour <= routes.harbour_r
    local result_pair = {
        land = pair.reach.land and true or false,
        hover = pair.reach.hover and true or false,
        steep = pair.reach.steep and true or false,
        amphibious = pair.reach.amphibious and true or false,
        ship = sea_near and true or false,
        sea_ok = sea_near and true or false,
        water = 0,
        land_stand_i = false,
        land_stand_j = false,
    }
    if land_name ~= nil then
        result_pair.land_stand_i = stood(land_name, pair.own.x, pair.own.z)
        result_pair.land_stand_j = stood(land_name, pair.enemy.x, pair.enemy.z)
    end
    local land_len = nil
    local ship_len = nil
    if pair.land_route ~= nil then
        land_len = pair.land_route.length
    end
    if pair.ship_route ~= nil then
        ship_len = pair.ship_route.length
    end
    local access = math.max(0, harbour) + math.max(0, enemy_harbour)
    local sea_ratio = 0
    if result_pair.land and pair.sea_shared and type(land_len) == "number" and land_len > 0 and type(ship_len) == "number" then
        sea_ratio = (ship_len + 16 * access) / land_len
        if sea_near then
            result_pair.ship_ratio = sea_ratio
        end
    end
    local land_fx, land_fz = class_fp(picked, "land")
    local ship_fx, ship_fz = class_fp(picked, "ship")
    local land_cells = route_cells(pair.land_route, land_fx, land_fz)
    local ship_cells = route_cells(pair.ship_route, ship_fx, ship_fz)
    if #land_cells > 0 then
        local sea = map.sea_level or 0
        local wet = 0
        for index = 1, #land_cells do
            local height = map:height(whole(land_cells[index][1]), whole(land_cells[index][2]))
            if type(height) == "number" and height < sea then
                wet = wet + 1
            end
        end
        result_pair.water = wet / #land_cells
    end
    if sea_near and #land_cells > 0 and #ship_cells > 0 then
        local mark = {}
        for index = 1, #land_cells do
            mark[land_cells[index][2] * 1000003 + land_cells[index][1]] = true
        end
        local hits = 0
        for index = 1, #ship_cells do
            local id = ship_cells[index][2] * 1000003 + ship_cells[index][1]
            if mark[id] then
                hits = hits + 1
            end
        end
        result_pair.overlap = hits / #ship_cells
    end
    local label = routes.pair_class(result_pair)
    local shortcut = result_pair.sea_ok and result_pair.ship_ratio ~= nil and result_pair.ship_ratio <= routes.shortcut
    local land_ratio = 0
    if result_pair.land and type(land_len) == "number" then
        local ax = routes.anchor(pair.own.x, land_fx)
        local az = routes.anchor(pair.own.z, land_fz)
        local bx = routes.anchor(pair.enemy.x, land_fx)
        local bz = routes.anchor(pair.enemy.z, land_fz)
        local straight = math.floor(math.sqrt((ax - bx) * (ax - bx) + (az - bz) * (az - bz)) * 1000 + 0.5)
        if straight > 0 then
            land_ratio = (land_len / 16) / (straight / 1000)
        elseif land_len == 0 then
            land_ratio = 1
        end
    end
    local function reached_bit(family)
        return pair.reach[family] and 1 or 0
    end
    return {
        known = 1,
        class = routes.rollup({label}, {shortcut and true or false}),
        pairs = 1,
        harbour = harbour,
        enemy_harbour = enemy_harbour,
        sea_shared = pair.sea_shared and 1 or 0,
        sea_near = sea_near and 1 or 0,
        sea_ratio = sea_ratio,
        land_ratio = land_ratio,
        water = result_pair.water or 0,
        reach = {
            land = reached_bit("land"),
            steep = reached_bit("steep"),
            hover = reached_bit("hover"),
            ship = reached_bit("ship"),
            amphibious = reached_bit("amphibious"),
        },
        own_x = pair.own.x,
        own_z = pair.own.z,
        enemy_x = pair.enemy.x,
        enemy_z = pair.enemy.z,
    }
end

-- The seat's start and the nearest start of a player not allied with it,
-- in whole world units; nil when either is unknown.
local function seat_and_enemy()
    local rows = me:players() or {}
    local mine = nil
    for index = 1, #rows do
        if rows[index].player == me.player then
            mine = rows[index]
        end
    end
    if mine == nil or mine.start_x == nil then
        return nil
    end
    local mx = fixed_number(mine.start_x)
    local mz = fixed_number(mine.start_z)
    if mx == nil or mz == nil then
        return nil
    end
    local best = nil
    local enemy = nil
    for index = 1, #rows do
        local row = rows[index]
        if row.player ~= me.player and not row.allied and row.start_x ~= nil then
            local ex = fixed_number(row.start_x)
            local ez = fixed_number(row.start_z)
            if ex ~= nil and ez ~= nil then
                local dist = (mx - ex) * (mx - ex) + (mz - ez) * (mz - ez)
                if best == nil or dist < best then
                    best = dist
                    enemy = {x = ex, z = ez}
                end
            end
        end
    end
    if enemy == nil then
        return nil
    end
    return {x = mx, z = mz}, enemy
end

local function finish(result)
    routes.result = result
    routes.ready = true
    return true
end

function routes.advance()
    if routes.ready then
        return true
    end
    if game == nil or game.map == nil then
        if routes.options.pairs ~= nil then
            routes.results = {}
        end
        return finish(empty_result())
    end
    local work = routes.work
    local map = game.map

    if routes.phase == "units" then
        -- The match's unit types' movement numbers, a slice at a time: they
        -- choose the weight row (the class list alone cannot tell two
        -- versions apart that load the same classes).
        if work.unit_index == nil then
            work.unit_index = 1
            work.unit_keys = {}
            work.unit_seen = {}
            work.type_counts = {}
            work.footprints = {}
            local listed = map:classes() or {}
            for index = 1, #listed do
                local class = listed[index]
                if type(class.name) == "string" then
                    work.footprints[string.upper(class.name)] = {whole(class.footprint_x), whole(class.footprint_z)}
                end
            end
        end
        local list = units
        local count = 0
        if type(list) == "table" or type(list) == "userdata" then
            count = #list
        end
        local last = math.min(count, work.unit_index + UNITS_PER_SLICE - 1)
        for index = work.unit_index, last do
            local key = unit_signature(list[index], work.footprints)
            if key ~= nil then
                if not work.unit_seen[key] then
                    work.unit_seen[key] = true
                    work.unit_keys[#work.unit_keys + 1] = key
                end
                work.type_counts[key] = (work.type_counts[key] or 0) + 1
            end
        end
        work.unit_index = last + 1
        if work.unit_index > count then
            routes.phase = "seats"
        end
        return false
    end

    if routes.phase == "seats" then
        local listed = map:classes()
        if listed == nil then
            if routes.options.pairs ~= nil then
                routes.results = {}
            end
            return finish(empty_result())
        end
        local type_counts = nil
        if #work.unit_keys > 0 then
            type_counts = work.type_counts
        end
        work.picked = routes.pick(listed, work.unit_keys, type_counts)
        work.cache = {harbour = {}}
        work.pairs = {}
        if routes.options.pairs ~= nil then
            for index, asked in ipairs(routes.options.pairs) do
                work.pairs[index] = {
                    own = {x = asked.own.x, z = asked.own.z},
                    enemy = {x = asked.enemy.x, z = asked.enemy.z},
                    picked = work.picked, reach = {}, step = 1,
                }
            end
        else
            if me == nil or me.players == nil then
                return finish(empty_result())
            end
            local own, enemy = seat_and_enemy()
            if own == nil then
                return finish(empty_result())
            end
            work.pairs[1] = {own = own, enemy = enemy, picked = work.picked, reach = {}, step = 1}
        end
        work.at = 1
        routes.phase = "pairs"
        if #work.pairs == 0 then
            routes.results = {}
            return finish(empty_result())
        end
        return false
    end

    -- One slice of the current pair.
    local pair = work.pairs[work.at]
    if pair_step(pair, work.cache) then
        pair.result = pair_result(pair)
        pair.land_route = nil
        pair.ship_route = nil
        work.at = work.at + 1
        if work.at > #work.pairs then
            if routes.options.pairs ~= nil then
                routes.results = {}
                for index = 1, #work.pairs do
                    routes.results[index] = work.pairs[index].result
                end
            end
            return finish(work.pairs[1].result)
        end
    end
    return false
end

return routes
