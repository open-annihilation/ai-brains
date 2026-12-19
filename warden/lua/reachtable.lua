-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The mix strong players keep between ground, air and sea, learned from the
-- decoded TA Demos archive (learned-brains/train/skills/reach/mix.py). Derived
-- from the recordings, so it stays out of Git (decision 14): the local package
-- carries it, the committed one does not.

return {
    features = {"reach_ground", "reach_land", "reach_steep", "reach_ship", "near_harbours", "own_harbour", "enemy_harbour", "no_reach", "detour", "route_water", "map_water", "start_water", "enemy_air", "enemy_sea", "team"},
    phase_minutes = {5.0, 15.0, 30.0, 50.0},
    limit = 6.0,
    harbour_cut = 14,
    nonreach_ground = 0.139759,
    air_launch = {minutes = {5.04, 10.02, 16.56, 25.51, 37.77, 65.26}, metal = {130.0, 130.0, 143.0, 693.0, 1045.0, 1093.0}},
    air = {intercepts = {-1.438161, -0.749353, 0.374236, 1.092459}, weights = {-1.583947, -1.227043, 0.068508, -0.162258, -0.082633, -0.543241, 0.357107, 0.863128, 0.873804, 0.484412, 1.23365, -0.071466, 1.190987, -0.0899, 0.354407}},
    sea = {intercepts = {-1.304888, -2.391398, -2.181734, -1.989154}, weights = {-0.891945, -1.183157, -0.46246, 0.314525, 0.884125, -0.087367, 0.762005, -6.975229, 0.721469, 0.779739, 2.527376, 0.288354, 0.453907, 1.179498, 0.213123}},
}
