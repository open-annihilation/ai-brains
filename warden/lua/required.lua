-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- What a package must carry to play (R39, decision 83): "the new AI should
-- never fall back to classic, everything should be trained decision
-- models". A level that plays (learned, learned-medium, learned-easy,
-- learned-best, and record on a match seat) needs every network and table
-- the options in force ask for, and a package without one is refused when
-- the seat starts, with the piece named. `oa-tool brain check` seats the
-- brain, so a package missing a piece fails its check (the start phase,
-- naming each missing network and table). The level `classic` is the one
-- named comparison level: it plays Classic's rules and asks for nothing.
--
-- The list below is data, one piece a line, read by this module and by
-- `data/brainpack/required.py` (the packer refuses to build a package
-- without them, and its tests read the same lines):
--
--   <network|table> <name> [if <option> <is|isnt> <value>[,<value>]... [or <option> ...]]
--
-- A network is an id of the manifest's `networks:`; a table is a module of
-- the package (`lua/<name>.lua`, a dot for a folder). `is` needs the piece
-- when the option's value is one listed, `isnt` when it is none of them;
-- clauses joined by `or` need it when any holds. A toggle's value reads
-- `true` or `false`. A ticket that adds a network or a table to the brain
-- adds its line here, and the packer's source for it
-- (`train/nets/pack_all.py`, TABLES and NETWORKS).

local required = {}

-- The levels that play, and the one that is Classic by name.
required.PLAYED = {
    learned = true,
    ["learned-medium"] = true,
    ["learned-easy"] = true,
    ["learned-best"] = true,
    record = true,
}
required.COMPARISON = {classic = true}

required.PIECES = {
    "network production",
    "network strategy if net_strategy isnt false",
    "network value if net_value isnt none",
    "network enemy if net_enemy isnt false",
    "network army if net_army isnt false",
    "network work_go if work isnt classic",
    "network work_aim if work is aim,split",
    "network sites if defence is sites,predict,prepare,punish",
    "table scalers.production",
    "table netchoice if net_value isnt none or net_enemy isnt false",
    "table reachtable if reach isnt none",
    "table placementtable if defence isnt none",
    "table transporttable if reach is carry",
    "table commandertable if tactics is home,gather,focus,repair,cover",
    "table tempotable if opening is tempo",
    "table navaltable if opening is tempo",
    "table armytable if opening is tempo",
}

-- What each piece is for, in the words of the option that needs it.
required.WHY = {
    production = "the build draw",
    strategy = "the plan's spending split",
    value = "the chance of winning",
    enemy = "the enemy's projected force",
    army = "the army's squads",
    work_go = "when a standing army goes",
    work_aim = "where an army heads",
    ["scalers.production"] = "the production network's scaling",
    netchoice = "which of the value and enemy parts run as networks",
    reachtable = "the share of ground, air and sea",
    sites = "where a defence or a wall stands",
    placementtable = "the defences' share of spending and the walls strong players keep",
    transporttable = "when strong players carry units and where they put them down",
    commandertable = "where the commander stays: a radius from the start by minute and the map's gap",
    tempotable = "the tempo strong players keep",
    navaltable = "how dear the armed ships strong players field are, by water and minute",
    armytable = "how dear and how long-ranged strong players' armed units are among their kind, by minute",
}

local function split(text, separator)
    local out = {}
    for part in string.gmatch(text, "[^" .. separator .. "]+") do
        out[#out + 1] = part
    end
    return out
end

-- Whether `clause` ("<option> <is|isnt> <value>,...") holds for the options.
local function holds(clause, options)
    local words = split(clause, " ")
    local name, word, listed = words[1], words[2], words[3]
    if name == nil or listed == nil or (word ~= "is" and word ~= "isnt") then
        error("required: a piece's condition is '<option> is|isnt <value>,...', not '" .. clause .. "'", 0)
    end
    local given = nil
    if options ~= nil then
        given = options[name]
    end
    -- A toggle that is false reads "false": not `options[name] or nil`.
    local value = nil
    if given ~= nil then
        value = tostring(given)
    end
    local found = false
    for _, item in ipairs(split(listed, ",")) do
        if item == value then
            found = true
        end
    end
    if word == "is" then
        return found
    end
    return not found
end

-- A line's kind, name and conditions (a list of clauses; none: always).
local function parse(line)
    local kind, name, rest = string.match(line, "^(%S+) (%S+)(.*)$")
    if kind ~= "network" and kind ~= "table" then
        error("required: a piece is a network or a table, not '" .. line .. "'", 0)
    end
    local clauses = {}
    if rest ~= "" then
        local condition = string.match(rest, "^ if (.+)$")
        if condition == nil then
            error("required: after its name a piece may only say 'if <condition>', not '" .. line .. "'", 0)
        end
        for clause in string.gmatch(condition .. " or ", "(.-) or ") do
            clauses[#clauses + 1] = clause
        end
    end
    return kind, name, clauses
end

-- The pieces the options need: {kind = , name = } in the list's order.
function required.needed(options)
    local out = {}
    for _, line in ipairs(required.PIECES) do
        local kind, name, clauses = parse(line)
        local need = #clauses == 0
        for _, clause in ipairs(clauses) do
            if holds(clause, options) then
                need = true
            end
        end
        if need then
            out[#out + 1] = {kind = kind, name = name}
        end
    end
    return out
end

-- Whether the package carries a piece: a network of the manifest, or a
-- module of the package.
function required.present(piece)
    if piece.kind == "network" then
        local ok, found = pcall(brain.network, piece.name)
        return ok and found ~= nil
    end
    local ok, found = pcall(require, piece.name)
    return ok and found ~= nil
end

-- The needed pieces the package lacks. `has` is a test's stand-in for
-- `required.present`.
function required.missing(options, has)
    has = has or required.present
    local out = {}
    for _, piece in ipairs(required.needed(options)) do
        if not has(piece) then
            out[#out + 1] = piece
        end
    end
    return out
end

-- The refusal's words: each missing piece by name, networks then tables,
-- kept short because the engine cuts a seat's notice at 160 bytes.
function required.message(level, missing)
    local networks, tables = {}, {}
    for _, piece in ipairs(missing) do
        local list = piece.kind == "network" and networks or tables
        list[#list + 1] = piece.name
    end
    local parts = {}
    if #networks > 0 then
        parts[#parts + 1] = (#networks == 1 and "network " or "networks ") .. table.concat(networks, ", ")
    end
    if #tables > 0 then
        parts[#parts + 1] = (#tables == 1 and "table " or "tables ") .. table.concat(tables, ", ")
    end
    return string.format(
        "learned: the package lacks %s, so it cannot play level %s (a package for play carries every "
            .. "network and table its options need; only level classic plays Classic's rules)",
        table.concat(parts, " and "),
        level
    )
end

-- Whether a seat at this level plays (and so needs the pieces): a played
-- level on a match seat. A replay seat only watches and records.
function required.plays(level, replay)
    return replay ~= true and required.PLAYED[level] == true
end

-- The start check (brain.lua): raises, naming every piece the options need
-- and the package lacks. `has` is a test's stand-in.
function required.check(level, options, replay, has)
    if not required.plays(level, replay) then
        return
    end
    local missing = required.missing(options, has)
    if #missing > 0 then
        error(required.message(level, missing), 0)
    end
end

-- A loader's answer for a piece that is not there at a level that plays: it
-- raises instead of playing a rule of Classic's in its place.
function required.fail(kind, name, level)
    error(required.message(level or "learned", {{kind = kind, name = name}}), 0)
end

return required
