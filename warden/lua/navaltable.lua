-- R43 round 7's ship-quality target (data/openings/r43naval.py): the log of the metal-weighted mean
-- metal of the armed ships players picked, by the map's water share (rows) and the game minute
-- (columns); nil: too few picks.
return {
    water_bands = {0.0, 0.1, 0.3, 0.5},
    minutes = {0, 10, 20, 30, 45, 60},
    log_metal = {
        {nil, nil, nil, nil, nil, nil},
        {nil, 6.9501, 7.4303, 7.4190, 7.3979, nil},
        {5.5571, 6.6117, 7.0459, 8.4228, 11.5077, 11.2675},
        {5.5720, 6.5077, 7.7857, 10.2228, 10.9985, 11.5615},
    },
}
