-- The trackage: what connects to what, how to get from one signal to another, and the track sections
-- (kolejové úseky) the interlocking locks and the detector watches. Nothing here knows about the state of
-- the station, that is the job of interlocking.lua.
local unicode = require("unicode")

local route = {}

-- Grid convention: y increases downward, matching the GUI/screen coordinate system.
local DIRS = {
    U = {dx = 0, dy = -1},
    D = {dx = 0, dy = 1},
    L = {dx = -1, dy = 0},
    R = {dx = 1, dy = 0},
}
local DIR_ORDER = {"L", "R", "U", "D"}
local OPPOSITE = {U = "D", D = "U", L = "R", R = "L"}
route.DIRS = DIRS
route.OPPOSITE = OPPOSITE

-- Glyph -> set of cardinal directions it connects to, as seen from the cell itself.
local GLYPH_DIRS = {
    ["═"] = {L = true, R = true},
    ["║"] = {U = true, D = true},
    ["╔"] = {D = true, R = true},
    ["╗"] = {D = true, L = true},
    ["╚"] = {U = true, R = true},
    ["╝"] = {U = true, L = true},
    -- Buffer stops (end of track): the crossbar is the wall, track continues only on the open side.
    ["╞"] = {R = true},
    ["╡"] = {L = true},
    ["╥"] = {D = true},
    ["╨"] = {U = true},
    -- Fixed three-way junctions (plain Track glyphs, not a Switch -- always open all three
    -- ways at once, no throwable position). The search tries each onward direction.
    ["╠"] = {U = true, D = true, R = true},
    ["╣"] = {U = true, D = true, L = true},
    ["╦"] = {L = true, R = true, D = true},
    ["╩"] = {L = true, R = true, U = true},
    -- Tunnel mouths: purely decorative, pass straight through.
    ["⦗"] = {L = true, R = true},
    ["⦘"] = {L = true, R = true},
    ["︹"] = {U = true, D = true},
    ["︺"] = {U = true, D = true},
}
route.GLYPH_DIRS = GLYPH_DIRS

local CURVE_GLYPHS = {["╗"] = true, ["╝"] = true, ["╚"] = true, ["╔"] = true}

-- Signal facing icon -> direction of authorized travel through the signal.
local FACING_DIR = {
    ["<"] = "L", ["◀"] = "L", ["◁"] = "L", ["˂"] = "L",
    [">"] = "R", ["▶"] = "R", ["▷"] = "R", ["˃"] = "R",
    ["^"] = "U", ["▲"] = "U", ["△"] = "U", ["˄"] = "U",
    ["V"] = "D", ["▼"] = "D", ["▽"] = "D", ["˅"] = "D",
}

local function key(x, y)
    return x .. "," .. y
end
route.key = key

local function linkKey(x1, y1, x2, y2)
    return x1 .. "," .. y1 .. "|" .. x2 .. "," .. y2
end

local function countDirs(dirs)
    local n = 0
    for _ in pairs(dirs) do n = n + 1 end
    return n
end

function route.isCurveGlyph(glyph)
    return CURVE_GLYPHS[glyph] == true
end

-- Speed through the curved position of a switch, from the 7th element of its Config.Switches entry
-- ({x, y, iconDefault, iconToggled, name, inverted, speed}); 40 km/h when it is missing or not a number.
route.DEFAULT_SWITCH_SPEED = 40
function route.switchSpeed(switch)
    local speed = tonumber(switch[7])
    if speed and speed > 0 then
        return speed
    end
    return route.DEFAULT_SWITCH_SPEED
end

-- "OPrS1", "IIOPrS1": a repeating distant signal; returns its main signal
function route.repeatDistant(name)
    return name:match("^[IVX]*OPr(.+)$")
end

function route.classifySignal(name)
    local prefix = name:sub(1, 2)
    if prefix == "Se" then
        return "shunting"
    elseif prefix == "Pr" or route.repeatDistant(name) then
        return "expect"
    elseif prefix == "VS" or prefix == "VL" then
        return "inserted"
    elseif prefix == "Sc" or prefix == "Lc" then
        return "repeater"
    end
    return "main"
end

-- signals trains obey: everything but shunting and distant signals
function route.isTrainSignal(kind)
    return kind == "main" or kind == "inserted" or kind == "repeater"
end

-- Layouts of more stations on one network end every name with the same mark of the station ("S1Lu", "Vy13Lu"). Returns
-- that mark, or nil; the operator sees the names without it.
function route.stationMark(config)
    local count, total = {}, 0
    for _, list in ipairs({config.Signals or {}, config.Switches or {}}) do
        for _, e in ipairs(list) do
            local name = tostring(list == config.Switches and e[5] or e[3])
            local mark = name:match("[%d%a]([A-Z][a-z])$")
            total = total + 1
            if mark then count[mark] = (count[mark] or 0) + 1 end
        end
    end
    for mark, n in pairs(count) do
        if n >= 3 and n >= total * 0.8 then return mark end
    end
    return nil
end

-- Builds the cell adjacency graph from a loaded config table (Config from config.lua).
function route.buildGraph(config)
    local cells = {}
    local signalsByName = {}
    local signalAt = {}

    for _, t in pairs(config.Tracks or {}) do
        local x, y, glyphs = t[1], t[2], t[3]
        for i = 1, unicode.len(glyphs) do
            local ch = unicode.sub(glyphs, i, i)
            local dirs = GLYPH_DIRS[ch]
            if dirs then
                cells[key(x + i - 1, y)] = {kind = "track", dirs = dirs, glyph = ch, x = x + i - 1, y = y}
            end
        end
    end

    for _, s in pairs(config.Switches or {}) do
        local x, y, iconDefault, iconToggled, name = s[1], s[2], s[3], s[4], s[5]
        -- s[6] = inverted (see utils.switchActivateState), s[7] = speed through the curved position in km/h
        -- (like the EMZZ "rychlost do odbočky"); without it 40 km/h, the usual diverging speed
        cells[key(x, y)] = {kind = "switch", name = name, iconDefault = iconDefault, iconToggled = iconToggled,
            speed = route.switchSpeed(s), x = x, y = y}
    end

    for _, c in pairs(config.Crossings or {}) do
        local x, y, _, iconToggled, name = c[1], c[2], c[3], c[4], c[5]
        -- The default icon (e.g. "╪") is a decorative road-crossing marker; the toggled icon
        -- is always the plain rail glyph, so it's what actually determines rail connectivity.
        local dirs = GLYPH_DIRS[iconToggled]
        if dirs then
            cells[key(x, y)] = {kind = "crossing", name = name, dirs = dirs, glyph = iconToggled, x = x, y = y}
        end
    end

    for _, sig in pairs(config.Signals or {}) do
        local x, y, name, facingIcon = sig[1], sig[2], sig[3], sig[4]
        local dir = FACING_DIR[facingIcon]
        signalsByName[name] = {name = name, x = x, y = y, dir = dir, kind = route.classifySignal(name)}

        local k = key(x, y)
        signalAt[k] = name
        if not cells[k] and dir then
            -- Some layouts leave the signal's own cell out of the Tracks data entirely
            -- (the signal glyph fills the gap visually); synthesize a plain pass-through
            -- connector along its facing axis so the cell chain isn't broken.
            local horizontal = dir == "L" or dir == "R"
            cells[k] = {kind = "track", dirs = horizontal and GLYPH_DIRS["═"] or GLYPH_DIRS["║"],
                glyph = horizontal and "═" or "║", x = x, y = y}
        end
    end

    return {cells = cells, signalsByName = signalsByName, signalAt = signalAt}
end

function route.cellAt(graph, x, y)
    return graph.cells[key(x, y)]
end

-- Given a cell and the direction of travel used to arrive at it, returns the list of
-- possible continuations: {{dir = "R"[, icon = "═"]}, ...}. For switch cells, both icon
-- states are considered (unless a state was already committed earlier on this path),
-- straight/collinear icons are tried before curved ones so the straightest route wins ties.
local function continuationsFor(cell, cameFromDir, committed)
    local entrySide = OPPOSITE[cameFromDir]
    local results = {}

    if cell.kind == "switch" then
        local first, second = cell.iconDefault, cell.iconToggled
        if CURVE_GLYPHS[first] and not CURVE_GLYPHS[second] then
            first, second = second, first
        end
        for i = 1, 2 do
            local icon = i == 1 and first or second
            local dirs = GLYPH_DIRS[icon]
            if (committed == nil or committed == icon) and dirs and dirs[entrySide] then
                for _, d in ipairs(DIR_ORDER) do
                    if d ~= entrySide and dirs[d] then
                        results[#results + 1] = {dir = d, icon = icon}
                    end
                end
            end
        end
    else
        local dirs = cell.dirs
        if dirs and dirs[entrySide] then
            -- A fixed junction (╠╣╦╩) offers more than one continuation: straight on before turning,
            -- same principle as switches preferring their straight icon over the curved one.
            if dirs[cameFromDir] then
                results[#results + 1] = {dir = cameFromDir}
            end
            for _, d in ipairs(DIR_ORDER) do
                if d ~= entrySide and d ~= cameFromDir and dirs[d] then
                    results[#results + 1] = {dir = d}
                end
            end
        end
    end

    return results
end

-- the position a switch was committed to earlier on the way to this node (the way is a chain of parents)
local function committedIcon(node, name)
    while node do
        if node.switch == name then return node.icon end
        node = node.parent
    end
    return nil
end

-- Breadth-first search from the node start = {x, y, dir}: the cell and the direction it is entered in (it may be
-- the end of an earlier search, the way goes on then). goal(node) ends it with the node.
--
-- Breadth-first, not depth-first: the first route found is a shortest one (fewest cells), which is what a
-- dispatcher expects; a depth-first one finishes "keep going straight" first and finds roundabout routes
-- through a distant switch. visited (cell + direction) is shared by the whole search, so the queue stays
-- linear in the size of the station. The way back is kept in parent links, not copied into every node: a
-- computer in the game has little memory.
local function search(graph, start, goal, avoidX, avoidY)
    local visited = {[key(start.x, start.y) .. start.dir] = true}
    local queue = {start}
    local head = 1
    while head <= #queue do
        local node = queue[head]
        queue[head] = false
        head = head + 1
        if goal(node) then return node end
        local cell = graph.cells[key(node.x, node.y)]
        if cell then
            local committed = cell.kind == "switch" and committedIcon(node, cell.name) or nil
            for _, opt in ipairs(continuationsFor(cell, node.dir, committed)) do
                local vec = DIRS[opt.dir]
                local nx, ny = node.x + vec.dx, node.y + vec.dy
                local sk = key(nx, ny) .. opt.dir
                -- Never step back onto the entrance's own cell: it's the start of the route, not a waypoint.
                if not visited[sk] and not (nx == avoidX and ny == avoidY) then
                    visited[sk] = true
                    queue[#queue + 1] = {x = nx, y = ny, dir = opt.dir, parent = node,
                        switch = opt.icon and cell.name or nil, icon = opt.icon}
                end
            end
        end
    end
    return nil
end

-- The found way as {switches = {[name] = icon}, crossings = {[name] = true}, cells = {{x, y}, ...},
-- allStraight = bool, arrivalDir = dir}; startX, startY = the cell of the entrance, put in front.
local function resultOf(graph, node, startX, startY)
    local reversed, switches, crossings = {}, {}, {}
    local allStraight = true
    local n = node
    while n do
        reversed[#reversed + 1] = n
        if n.switch then
            switches[n.switch] = n.icon
            if CURVE_GLYPHS[n.icon] then allStraight = false end
        end
        n = n.parent
    end
    local cells = {}
    if startX then cells[1] = {x = startX, y = startY} end
    for i = #reversed, 1, -1 do
        local c = reversed[i]
        cells[#cells + 1] = {x = c.x, y = c.y}
        local cell = graph.cells[key(c.x, c.y)]
        if cell and cell.kind == "crossing" then crossings[cell.name] = true end
    end
    return {switches = switches, crossings = crossings, cells = cells, allStraight = allStraight, arrivalDir = node.dir}
end

-- The first node behind the entrance signal, then on through the variant points (via = {{x, y}, ...}).
local function startNode(graph, entranceName, dirOverride, via)
    local entrance = graph.signalsByName[entranceName]
    local dir = dirOverride or (entrance and entrance.dir)
    if not entrance or not dir then return nil end
    local node = {x = entrance.x + DIRS[dir].dx, y = entrance.y + DIRS[dir].dy, dir = dir}
    for _, point in ipairs(via or {}) do
        node = search(graph, node, function(n) return n.x == point.x and n.y == point.y end, entrance.x, entrance.y)
        if not node then return nil end
    end
    return node, entrance
end

-- Finds a route from entranceName to exitName. entranceName forces the route's first step in ITS OWN facing
-- direction (a signal only permits movement one way), unless dirOverride is given; exitName is purely
-- positional -- the route just needs to reach its cell, whichever way it faces: an exit may deliberately face
-- "backwards" (selecting VL3 to mean "track 3" though the train travels against it).
-- opts (all optional): dirOverride; via = variant points; strict = the exit must be reached in its own direction.
function route.findPath(graph, entranceName, exitName, opts)
    opts = opts or {}
    local exit = graph.signalsByName[exitName]
    local start, entrance = startNode(graph, entranceName, opts.dirOverride, opts.via)
    if not start or not exit then return nil end
    local node = search(graph, start, function(n)
        return n.x == exit.x and n.y == exit.y and (not opts.strict or n.dir == exit.dir)
    end, entrance.x, entrance.y)
    if not node then return nil end
    local result = resultOf(graph, node, entrance.x, entrance.y)
    result.exitName = exitName
    return result
end

-- Builds a route from entranceName through an arbitrary clicked point (x, y) and onward to whatever signal
-- comes next, so the operator can point at the track (its section is the end of the route) instead of a signal.
-- opts.accept(kind) says which signals end the route; without it the signals of trains. When no signal follows
-- the point (a line track, a dead end), the route ends at the last signal before the point; opts.isTrack(x, y) = the
-- point is on a station track, where a route may also end without any signal: at the end of the track then.
-- Returns the same as findPath (exitName nil and trackEnd = true for such a track), or nil.
function route.findPathThroughPoint(graph, entranceName, x, y, opts)
    opts = opts or {}
    local accept = opts.accept or route.isTrainSignal
    local start, entrance = startNode(graph, entranceName, opts.dirOverride, opts.via)
    if not start then return nil end
    local node = search(graph, start, function(n) return n.x == x and n.y == y end, entrance.x, entrance.y)
    if not node then return nil end

    local function signalAt(n)
        local name = graph.signalAt[key(n.x, n.y)]
        return name ~= nil and name ~= entranceName and accept(graph.signalsByName[name].kind)
    end
    local found = search(graph, node, signalAt, entrance.x, entrance.y)
    if not found then
        found = node.parent
        while found and not signalAt(found) do found = found.parent end
        -- a signal against the train right before the point marks the track; any other one leaves it out of the route
        local marks = found and graph.signalsByName[graph.signalAt[key(found.x, found.y)]].dir ~= found.dir
        if not marks and opts.isTrack and opts.isTrack(x, y) then
            local result = resultOf(graph, node, entrance.x, entrance.y)
            local _, why, walked = route.nextSignal(graph, x, y, result.arrivalDir, accept)
            if why ~= "switch" then
                for _, c in ipairs(walked) do result.cells[#result.cells + 1] = c end
                result.exitName, result.trackEnd = nil, true
                return result
            end
        end
    end
    if not found then return nil end
    local result = resultOf(graph, found, entrance.x, entrance.y)
    result.exitName = graph.signalAt[key(found.x, found.y)]
    return result
end

local function dirFromVector(dx, dy)
    for d, vec in pairs(DIRS) do
        if vec.dx == dx and vec.dy == dy then
            return d
        end
    end
    return nil
end
route.dirFromVector = dirFromVector

-- Given a route's result, returns every signal (any kind, any name) whose cell the route
-- passes through -- excluding the entrance's own cell (index 1 of result.cells) -- paired
-- with the direction the route actually travels through that cell and its index within
-- result.cells: {{name = "S1-3", travelDir = "L", index = 7}, ...}. Compare travelDir
-- against that signal's own .dir to know whether it was passed "the right way" (and should
-- have its state updated) or merely passed through/against its facing (and must be left
-- alone). index is what lets route.segmentSpeed check curvature between two specific
-- signals along the path, rather than the route as a whole.
function route.signalsAlongRoute(graph, result)
    local found = {}
    for i = 2, #result.cells do
        local prev, cur = result.cells[i - 1], result.cells[i]
        local name = graph.signalAt[key(cur.x, cur.y)]
        if name then
            found[#found + 1] = {name = name, travelDir = dirFromVector(cur.x - prev.x, cur.y - prev.y), index = i}
        end
    end
    return found
end

-- Speed limit of the stretch of a built route between result.cells[fromIndex] and result.cells[toIndex]
-- (inclusive): the lowest speed of the switches used in their curved position (each from its Config.Switches
-- entry, 40 km/h by default), or nil when the stretch is straight. A signal whose own stretch is straight does
-- not show a speed because of a curve somewhere else on the route.
function route.segmentSpeed(graph, result, fromIndex, toIndex)
    if fromIndex > toIndex then
        fromIndex, toIndex = toIndex, fromIndex
    end
    local speed
    for i = fromIndex, toIndex do
        local c = result.cells[i]
        local cell = graph.cells[key(c.x, c.y)]
        if cell and cell.kind == "switch" then
            local icon = result.switches[cell.name]
            if icon and CURVE_GLYPHS[icon] then
                if not speed or cell.speed < speed then
                    speed = cell.speed
                end
            end
        end
    end
    return speed
end

-- Checks (x, y) itself first (before walking anywhere), then walks forward in travelDir,
-- finds the first Main/Inserted/Repeater signal reached facing that same direction of
-- travel -- any signal that carries a real state a following signal could react to
-- (shunting/expect signals are just pass-through markers, and a signal facing the opposite
-- way is for the other direction, so both are skipped, not stopped at). Checking the
-- starting position itself matters for a route's own exit: if it's approached facing the
-- SAME way it's posted, it IS the next real authority (nothing needs to be found beyond
-- it) -- only a "backwards" exit (used as a pure location marker, e.g. selecting a track by
-- its Inserted signal) needs the walk to continue past it. Returns name = nil when no such
-- signal is reachable; the second return distinguishes WHY: "switch" if the walk hit a switch
-- (or a fixed junction) first (the next signal depends on a position nothing here has set, so it's
-- ambiguous which one comes next), "buffer" at a buffer stop, "end" where the model ends (a line).
-- The third return is the list of cells behind (x, y) up to that place (the signal included).
function route.nextSignal(graph, x, y, travelDir, accept)
    accept = accept or route.isTrainSignal
    local walked = {}
    if not travelDir then
        return nil, "end", walked
    end

    local function signalAt(cx, cy, dir)
        local name = graph.signalAt[key(cx, cy)]
        local sig = name and graph.signalsByName[name]
        return sig and sig.dir == dir and accept(sig.kind) and name or nil
    end

    local startMatch = signalAt(x, y, travelDir)
    if startMatch then
        return startMatch, nil, walked
    end

    local visited = {}
    local cx, cy, dir = x, y, travelDir
    -- (the direction in which the track leaves the starting cell, when that is a bend)
    local first = graph.cells[key(x, y)]
    if first and first.kind ~= "switch" and first.dirs and first.dirs[OPPOSITE[dir]] and not first.dirs[dir] then
        for _, d in ipairs(DIR_ORDER) do
            if d ~= OPPOSITE[dir] and first.dirs[d] then dir = d break end
        end
    end
    while true do
        local vec = DIRS[dir]
        local before = graph.cells[key(cx, cy)]
        if before and before.kind ~= "switch" and before.dirs and not before.dirs[dir] then
            return nil, "buffer", walked
        end
        cx, cy = cx + vec.dx, cy + vec.dy
        local k = key(cx, cy)
        local cell = graph.cells[k]
        if visited[k] or not cell then
            return nil, "end", walked
        end
        visited[k] = true
        if cell.kind == "switch" or countDirs(cell.dirs) > 2 then
            return nil, "switch", walked
        end
        if not cell.dirs[OPPOSITE[dir]] then
            return nil, "end", walked
        end
        walked[#walked + 1] = {x = cx, y = cy}

        local found = signalAt(cx, cy, dir)
        if found then
            return found, nil, walked
        end

        if countDirs(cell.dirs) == 1 then
            return nil, "buffer", walked
        end
        for _, d in ipairs(DIR_ORDER) do
            if d ~= OPPOSITE[dir] and cell.dirs[d] then dir = d break end
        end
    end
end

---------------------------------------------------------------------------------------------------
-- Track sections
--
-- A track section is the track between two "nodes": switches, signals and ends of the track; exactly the
-- sections of the SignalCraft station file, so the detector (signalcraft_detector) reports them by the same
-- id. The generator writes them to Config.Sections:
--   {"k1", "1. kolej", "kolej", "71,24,8;80,24,5;@79,24,80,24"}
--   id, name, type, runs of cells "x,y,length" and "@x1,y1,x2,y2" for a section without own cells between two
--   neighbouring nodes. Types: pu / vu / puvu (line), kolej, vyhybkovy, kolejovy.
-- A config without them (written by hand, an older generator) gets its sections here.

local function parseSections(config, sections, order, cellSection, linkSection)
    for _, s in ipairs(config.Sections or {}) do
        local id = tostring(s[1])
        local section = {id = id, name = s[2] or id, type = s[3] or "kolejovy", cells = {}, switches = {}, given = true}
        for part in tostring(s[4] or ""):gmatch("[^;]+") do
            local x1, y1, x2, y2 = part:match("^@(%d+),(%d+),(%d+),(%d+)$")
            if x1 then
                linkSection[linkKey(x1, y1, x2, y2)] = id
                linkSection[linkKey(x2, y2, x1, y1)] = id
            else
                local x, y, n = part:match("^(%d+),(%d+),(%d+)$")
                if x then
                    x, y, n = tonumber(x), tonumber(y), tonumber(n)
                    for i = 0, n - 1 do
                        cellSection[key(x + i, y)] = id
                        section.cells[#section.cells + 1] = {x = x + i, y = y}
                    end
                end
            end
        end
        if not sections[id] then
            sections[id] = section
            order[#order + 1] = id
        end
    end
end

-- "K. 1", "Kol. 3b", "Kolej 3a", "3. kolej" or just "3" next to a track is its number
local function trackNumber(text)
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    return text:match("^[Kk]o?l?e?j?%.?%s*(%d+%a?)$") or text:match("^(%d+%a?)%.?%s*[Kk]?o?l?e?j?%.?$")
end

function route.buildSections(graph, config)
    local sections, order, cellSection, linkSection = {}, {}, {}, {}
    parseSections(config, sections, order, cellSection, linkSection)

    local function isNode(k, cell)
        if cell.kind == "switch" or countDirs(cell.dirs) > 2 then return true end
        local name = graph.signalAt[k]
        return name ~= nil and graph.signalsByName[name].kind ~= "expect"
    end
    local function sidesOf(cell)
        if cell.kind ~= "switch" then return cell.dirs end
        local sides = {}
        for d in pairs(GLYPH_DIRS[cell.iconDefault] or {}) do sides[d] = true end
        for d in pairs(GLYPH_DIRS[cell.iconToggled] or {}) do sides[d] = true end
        return sides
    end

    -- the numbers of the tracks from the labels standing beside them
    local numberAt, numbered = {}, false
    for _, label in pairs(config.Labels or {}) do
        local number = trackNumber(tostring(label[3]))
        if number then
            numbered = true
            for dx = -4, 4 do
                for dy = -1, 1, 2 do
                    local k = key(label[1] + dx, label[2] + dy)
                    if graph.cells[k] and not numberAt[k] then numberAt[k] = number end
                end
            end
        end
    end

    -- the cells in the order of reading, so that the same layout always gets the same names
    local list = {}
    for k, cell in pairs(graph.cells) do list[#list + 1] = {k = k, cell = cell} end
    table.sort(list, function(a, b)
        if a.cell.y ~= b.cell.y then return a.cell.y < b.cell.y end
        return a.cell.x < b.cell.x
    end)

    local neighbour = {}  -- switch name -> {[dir] = {node = key, section = id, dir = side of the node the track enters}}
    local counter = 0
    local function newId(number)
        local id = number and "k" .. number
        if id and not sections[id] then return id end
        repeat
            counter = counter + 1
            id = "u" .. counter
        until not sections[id]
        return id
    end

    -- walks from the cell in direction d to the next node; returns the own cells of the track, the node, how it is entered
    local function walk(cell, d)
        local cells, seen = {}, {}
        local x, y = cell.x, cell.y
        while true do
            x, y = x + DIRS[d].dx, y + DIRS[d].dy
            local k = key(x, y)
            local n = graph.cells[k]
            if not n or seen[k] then return cells, nil, nil, not n end
            local sides = sidesOf(n)
            if not sides[OPPOSITE[d]] then return cells, nil, nil, true end
            if isNode(k, n) then return cells, k, OPPOSITE[d] end
            seen[k] = true
            cells[#cells + 1] = {x = x, y = y}
            local onward
            for _, o in ipairs(DIR_ORDER) do
                if o ~= OPPOSITE[d] and sides[o] then onward = o end
            end
            if not onward then return cells, nil, nil, false end
            d = onward
        end
    end

    local function addTrack(cells, a, b, open)
        local id
        for _, c in ipairs(cells) do id = id or cellSection[key(c.x, c.y)] end
        if #cells == 0 and a and b then
            id = linkSection[linkKey(a.x, a.y, b.x, b.y)]
        end
        if not id then
            local number
            for _, c in ipairs(cells) do number = number or numberAt[key(c.x, c.y)] end
            local switchEnds = (a and a.kind == "switch" and 1 or 0) + (b and b.kind == "switch" and 1 or 0)
            local type
            if (not a or not b) and open then type = "puvu"
            elseif number then type = "kolej"
            elseif switchEnds > 0 and (numbered or #cells <= 8) then type = "vyhybkovy"
            elseif a and b and not numbered then type = "kolej"
            else type = "kolejovy" end
            id = newId(type == "kolej" and number or nil)
            sections[id] = {id = id, name = number and type == "kolej" and number .. ". kolej" or id, type = type, cells = {}, switches = {}}
            order[#order + 1] = id
        end
        for _, c in ipairs(cells) do
            local k = key(c.x, c.y)
            if not cellSection[k] then
                cellSection[k] = id
                table.insert(sections[id].cells, c)
            end
        end
        if #cells == 0 and a and b then
            linkSection[linkKey(a.x, a.y, b.x, b.y)] = id
            linkSection[linkKey(b.x, b.y, a.x, a.y)] = id
        end
        return id
    end

    local done = {}
    for _, entry in ipairs(list) do
        if isNode(entry.k, entry.cell) then
            for _, d in ipairs(DIR_ORDER) do
                if sidesOf(entry.cell)[d] and not done[entry.k .. d] then
                    local cells, k, side, open = walk(entry.cell, d)
                    local other = k and graph.cells[k]
                    done[entry.k .. d] = true
                    if k then done[k .. side] = true end
                    if #cells > 0 or other then
                        local id = addTrack(cells, entry.cell, other, open)
                        local last = #cells > 0 and cellSection[key(cells[#cells].x, cells[#cells].y)] or id
                        local first = #cells > 0 and cellSection[key(cells[1].x, cells[1].y)] or id
                        if entry.cell.kind == "switch" then
                            neighbour[entry.cell.name] = neighbour[entry.cell.name] or {}
                            neighbour[entry.cell.name][d] = {node = k, side = side, section = first}
                            sections[first].switches[entry.cell.name] = true
                        end
                        if other and other.kind == "switch" then
                            neighbour[other.name] = neighbour[other.name] or {}
                            neighbour[other.name][side] = {node = entry.k, side = d, section = last}
                            sections[last].switches[other.name] = true
                        end
                    end
                end
            end
        end
    end
    -- tracks with no node at all (a loop, a plain line)
    for _, entry in ipairs(list) do
        if not isNode(entry.k, entry.cell) and not cellSection[entry.k] then
            local cells = {{x = entry.cell.x, y = entry.cell.y}}
            local seen = {[entry.k] = true}
            for _, d in ipairs(DIR_ORDER) do
                if entry.cell.dirs[d] then
                    for _, c in ipairs((walk(entry.cell, d))) do
                        if not seen[key(c.x, c.y)] then
                            seen[key(c.x, c.y)] = true
                            cells[#cells + 1] = c
                        end
                    end
                end
            end
            addTrack(cells, nil, nil, true)
        end
    end

    return {byId = sections, order = order, cellSection = cellSection, linkSection = linkSection, neighbour = neighbour}
end

-- The section between two neighbouring cells of a way (nil for a pair inside one section or a node itself).
local function sectionBetween(layout, a, b)
    return layout.linkSection[linkKey(a.x, a.y, b.x, b.y)]
end

-- The sections a way uses, in order: {{id = "u1", from = index of the first cell, to = index of the last one}, ...};
-- link = true: the section has no cell of its own, it lies between the cells from and from + 1.
function route.sectionsAlong(layout, cells)
    local out = {}
    local function add(id, i, link)
        local last = out[#out]
        if last and last.id == id then
            last.to = i
        else
            out[#out + 1] = {id = id, from = i, to = i, link = link}
        end
    end
    for i = 1, #cells do
        local c = cells[i]
        local id = layout.cellSection[key(c.x, c.y)]
        if id then
            add(id, i)
        elseif cells[i + 1] then
            local link = sectionBetween(layout, c, cells[i + 1])
            if link then add(link, i, true) end
        end
    end
    return out
end

-- The section in front of a signal, for a train that comes to it in direction dir.
function route.sectionBefore(graph, layout, x, y, dir)
    local vec = DIRS[OPPOSITE[dir]]
    local bx, by = x + vec.dx, y + vec.dy
    return layout.cellSection[key(bx, by)] or layout.linkSection[linkKey(x, y, bx, by)]
end

-- Flank protection (odvrat): the switches of the way whose other leg leads right to another switch want that
-- one turned away from it. Returns {[switch] = {icon = , of = switch it protects}}.
function route.flankSwitches(graph, layout, switches)
    local byName, flank, disputed = {}, {}, {}
    for _, cell in pairs(graph.cells) do
        if cell.kind == "switch" then byName[cell.name] = cell end
    end
    local function pointOf(cell)
        local a, b = GLYPH_DIRS[cell.iconDefault] or {}, GLYPH_DIRS[cell.iconToggled] or {}
        for d in pairs(a) do
            if b[d] then return d end
        end
        return nil
    end
    for name, icon in pairs(switches) do
        local cell = byName[name]
        local otherIcon = cell and (icon == cell.iconDefault and cell.iconToggled or cell.iconDefault)
        local point = cell and pointOf(cell)
        if point then
            for d in pairs(GLYPH_DIRS[otherIcon] or {}) do
                local way = d ~= point and layout.neighbour[name] and layout.neighbour[name][d]
                local n = way and way.node and graph.cells[way.node]
                if n and n.kind == "switch" and not switches[n.name] and pointOf(n) ~= way.side then
                    local away = (GLYPH_DIRS[n.iconDefault] or {})[way.side] and n.iconToggled or n.iconDefault
                    if flank[n.name] and flank[n.name].icon ~= away then disputed[n.name] = true end
                    flank[n.name] = {icon = away, of = name}
                end
            end
        end
    end
    for name in pairs(disputed) do flank[name] = nil end
    return flank
end

return route
