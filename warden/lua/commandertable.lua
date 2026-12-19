-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Where strong players keep the commander (R32): written by train/skills/commander/homes.py pack
-- from the archive's exports, so it is derived from the recordings and never committed.
-- Each curve is a log radius at the reference gap at each of `minutes`, with an exponent and a bend
-- on the log of the map's gap over the reference gap (lua/commander.lua, `commander.radius_of`).

return {
    version = 1,
    opening = 3.0,
    pull = "typical",
    reference_gap = 3000.0,
    minutes = {5.0, 8.0, 12.0, 20.0, 30.0, 45.0, 60.0},
    ranks = {
        stand_limit = 0.76,
        stand_typical = 0.44,
        build_limit = 0.76,
        extractor_limit = 0.76,
    },
    stand_limit = {
        curve = {6.06265, 6.69468, 6.78743, 6.85386, 6.83644, 6.92383, 6.96015},
        exponent = 0.0,
        bend = 0.0,
        gap_knots = {2500.0, 4000.0, 6000.0, 10000.0, 20000.0},
        gap_offsets = {0.0, 0.44016, 0.58012, 0.59586, 0.47931},
    },
    stand_typical = {
        curve = {5.44435, 5.8137, 5.99506, 6.25289, 6.43948, 6.55278, 6.59835},
        exponent = 0.0,
        bend = 0.0,
        gap_knots = {2500.0, 4000.0, 6000.0, 10000.0, 20000.0},
        gap_offsets = {0.0, 0.51649, 0.42166, 0.40296, 0.12267},
    },
    build_limit = {
        curve = {6.31029, 7.0686, 7.05128, 7.06433, 6.7697, 7.30025, 6.69609},
        exponent = 0.0,
        bend = 0.0,
        gap_knots = {2500.0, 4000.0, 6000.0, 10000.0, 20000.0},
        gap_offsets = {0.0, 0.53256, 0.57202, 0.77672, 0.23789},
    },
    extractor_limit = {
        curve = {6.60439, 7.09339, 7.16949, 7.23201, 7.21055, 6.89743, 7.55737},
        exponent = 0.0,
        bend = 0.0,
        gap_knots = {2500.0, 4000.0, 6000.0, 10000.0, 20000.0},
        gap_offsets = {0.0, 0.02676, 0.90428, 1.06134, 0.01964},
    },
    alert = {
        minutes = {3.0, 10.0, 15.0, 20.0, 30.0, 45.0},
        gap = {398.0, 398.0, 398.0, 398.0, 398.0, 398.0},
        level = 0.0902,
    },
}
