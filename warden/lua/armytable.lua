-- R43 round 8's army-quality target (data/openings/r43army.py): by the game minute, the metal-weighted
-- mean place of the armed units players picked among their family's types (z of the log of the
-- metal, and of the longest army weapon's reach); nil: too few picks.
return {
    least_types = 3,
    minutes = {0, 5, 10, 15, 20, 30, 45, 60, 90},
    z_metal = {-1.4143, -1.2042, -0.8317, -0.5310, -0.1694, 0.4665, 1.0801, 1.3643, 1.5156},
    z_reach = {-0.7845, -0.7220, -0.5616, -0.4198, -0.2399, 0.1443, 0.6007, 0.9147, 0.9153},
}
