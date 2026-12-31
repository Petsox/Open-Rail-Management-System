-- The interlocking (stavědlo): sets, locks and releases the routes, throws the switches, closes the crossings and
-- decides what the signals show. The logic is the one of the RZZ AŽD 71 desk of SignalCraft (RzzInterlocking):
--   a route waits until nothing stands in its way, throws its switches, locks its track sections and only then
--   lights its signal; the lock is released section by section behind the train; a cancelled route is released
--   after 5 s, with a train before the signal after 1 min (shunting) or 3 min (train).
-- Without a detector (signalcraft_detector) no section is ever known as occupied: routes stay until they are
-- cancelled by hand, everything else works the same.
--
-- The module does not touch the computer; the world comes in new{world = ...} (see controllers.world):
--   now()                      seconds
--   setSwitch(name, toggled), switchPosition(name) -> toggled or nil when nobody reports it
--   setCrossing(name, closed), crossingClosed(name) -> bool
--   setSignal(name, state) -> bool, validStates(name) -> set or nil, speedSign(name) -> text or nil
local route = require("route")
local aspects = require("aspects")

local Interlocking = {}
Interlocking.__index = Interlocking

-- seconds: from the lock of a route to its aspect; the time releases; the emergency release; how long a section
-- without a detector counts as occupied behind the signal; how long a switch throws
local RELAY_TIME, T_FREE, T_SHUNT, T_TRAIN = 1.5, 5, 60, 180
local T_EMERGENCY, UNDETECTED, THROW_TIME = 180, 30, 3
local QUICK = 2             -- so many short sections in a row can a quick train leave unseen
local PN_TIME, PN_MAX = 90, 180
local ARM_FAULT, CLOSED_LONG = 40, 600
Interlocking.QUEUE_SIZE = 15
Interlocking.PN_WARNING = 30

local WAITING, LOCKED = "ceka", "zaver"

local function sortedKeys(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    return keys
end

local function indexOf(list, value)
    for i, v in ipairs(list) do
        if v == value then return i end
    end
    return nil
end

function Interlocking.new(options)
    local self = setmetatable({}, Interlocking)
    self.config = options.config
    self.world = options.world
    self.graph = options.graph or route.buildGraph(options.config)
    self.layout = options.layout or route.buildSections(self.graph, options.config)
    self.mark = route.stationMark(options.config)
    self.onLog = options.log or function() end
    self.time = self.world.now()

    self.routes = {}      -- locked routes
    self.queue = {}       -- chosen ones waiting to be set (zásobník povelů)
    self.mode = "VZ"      -- VZ: the queue in its order; PV: only what is chosen now
    self.editing = false  -- EZ: the queue is unrolled and stands still
    self.nextId = 1

    self.occupied = {}    -- circuit -> bool, only the circuits the detector watches
    self.lost = false     -- the detector stopped answering: what it said last is not valid any more
    self.seenAt = {}      -- circuit -> when it was occupied for the last time
    self.numbers = {}     -- section -> train number
    self.tags = {}        -- unit key ("K:k1", "V:Vy1", "P:P1", "S:L") -> text of its label (štítek)
    self.closures = {}    -- unit key -> true: výluka
    self.blocked = {}     -- signal -> true: ZAM
    self.pn = {}          -- signal -> time when the calling-on signal goes out
    self.forced = {}      -- signal -> state set by hand (service)
    self.releaseChoice = {}   -- section -> true: chosen for the emergency release
    self.emergency = nil  -- {sections = {...}, till = time}
    self.timers = {[T_FREE] = {}, [T_SHUNT] = {}, [T_TRAIN] = {}}

    self.switches, self.switchOrder = {}, {}
    for _, s in ipairs(self.config.Switches or {}) do
        self.switches[s[5]] = {name = s[5], x = s[1], y = s[2], iconDefault = s[3], iconToggled = s[4], toggled = false}
        self.switchOrder[#self.switchOrder + 1] = s[5]
    end
    self.crossings, self.crossingOrder = {}, {}
    for _, c in ipairs(self.config.Crossings or {}) do
        local crossing = self.crossings[c[5]]
        if not crossing then
            crossing = {name = c[5], sections = {}, cells = {}, closed = false}
            self.crossings[c[5]] = crossing
            self.crossingOrder[#self.crossingOrder + 1] = c[5]
        end
        crossing.cells[#crossing.cells + 1] = {x = c[1], y = c[2]}
        local section = self.layout.cellSection[route.key(c[1], c[2])]
        if section then crossing.sections[section] = true end
    end
    self.signals, self.signalOrder = {}, {}
    for _, s in ipairs(self.config.Signals or {}) do
        local g = self.graph.signalsByName[s[3]]
        if g and not self.signals[s[3]] then
            local mainSignal = g.kind == "expect" and (route.repeatDistant(s[3]) or s[3]:sub(3)) or nil
            self.signals[s[3]] = {name = s[3], x = s[1], y = s[2], kind = g.kind, dir = g.dir, aspect = "stuj",
                main = mainSignal, valid = self.world.validStates(s[3]), repeating = mainSignal and route.repeatDistant(s[3]) ~= nil}
            self.signalOrder[#self.signalOrder + 1] = s[3]
        end
    end
    return self
end

function Interlocking:log(kind, text)
    self.onLog(kind, text)
end

---------------------------------------------------------------------------------------------------
-- names for the operator

function Interlocking:sectionName(id)
    local s = self.layout.byId[id]
    if not s then return id end
    -- "1. kolej" -> "1K", as the JOP writes it
    local number = s.name:match("^(%S+)%. kolej$")
    return number and number .. "K" or s.name
end

-- a name without the mark of the station ("S1Lu" -> "S1")
function Interlocking:shortName(name)
    local mark = self.mark
    if mark and #name > 2 and name:sub(-2) == mark then name = name:sub(1, -3) end
    return (name:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- "Vy13Lu" -> "13"
function Interlocking:switchName(name)
    name = self:shortName(name)
    if name:lower():sub(1, 2) == "vy" and #name > 2 then name = name:sub(3):gsub("^%s+", "") end
    return name
end

-- "VC S-1K"
function Interlocking:routeName(r)
    return r.kind .. " " .. self:shortName(r.from) .. "-" .. r.target
end

---------------------------------------------------------------------------------------------------
-- occupancy

-- true / false, nil when nothing watches the circuit
function Interlocking:occ(id)
    return self.occupied[id]
end

-- one circuit changed (the event "track_circuit" of the detector)
function Interlocking:circuit(name, occupied)
    self.time = self.world.now()
    self.occupied[name] = occupied
    if occupied then self.seenAt[name] = self.time end
    self:advance()
end

-- everything the detector knows, {name = occupied}; circuits not in it are not watched any more
function Interlocking:setOccupancy(states)
    self.time = self.world.now()
    if self.lost then
        self.lost = false
        self:log("spojení", "kolejové obvody znovu hlídány")
    end
    local changed = false
    for name in pairs(self.occupied) do
        if states[name] == nil then self.occupied[name] = nil changed = true end
    end
    for name, occupied in pairs(states) do
        if self.occupied[name] ~= occupied then
            self.occupied[name] = occupied
            changed = true
        end
        if occupied then self.seenAt[name] = self.time end
    end
    if changed then self:advance() end
    return changed
end

-- The detector stopped answering: every signal goes to stop, no route is set or released, until it answers again. The
-- signals of the locked routes light again by DN then.
function Interlocking:lose()
    if self.lost or next(self.occupied) == nil then return end
    self.time = self.world.now()
    self.lost = true
    for _, r in ipairs(self.routes) do
        if not r.passed then r.aspect, r.dropped = false, true end
    end
    self:log("porucha", "ztráta kolejových obvodů, návěstidla Stůj")
    self:advance()
end

-- A controller was connected (again): it is told everything anew.
function Interlocking:reconnected()
    for _, s in pairs(self.signals) do
        s.valid, s.state = self.world.validStates(s.name), nil
    end
    for _, c in pairs(self.crossings) do self.world.setCrossing(c.name, c.closed) end
    self:advance()
end

-- Now and then: signals that did not know a state or were not there are tried again.
function Interlocking:retry()
    for _, s in pairs(self.signals) do
        if s.refused or not s.valid then
            s.valid = self.world.validStates(s.name)
            if s.valid then s.state = nil end
        end
    end
end

-- a vehicle stands on the switch: its own circuit, without it a switch section next to it
function Interlocking:switchOccupied(name)
    local own = self:occ("V:" .. name)
    if own ~= nil then return own end
    for _, way in pairs(self.layout.neighbour[name] or {}) do
        local section = self.layout.byId[way.section]
        if section and section.type == "vyhybkovy" and self:occ(way.section) then return true end
    end
    return false
end

-- the section and everything in it a route could collide with
local function recently(self, id)
    return self:occ(id) == true or (self.seenAt[id] and self.time - self.seenAt[id] < 3)
end

---------------------------------------------------------------------------------------------------
-- locks

local function holds(r, section)
    local state = r.state[section]
    return state ~= nil and state ~= "x"
end

-- the locked route (other than except) holding the section
function Interlocking:lockOf(section, except)
    for _, r in ipairs(self.routes) do
        if r ~= except and holds(r, section) then return r end
    end
    return nil
end

-- the route holding the switch and the icon it holds it in
function Interlocking:switchHeld(name, except)
    for _, r in ipairs(self.routes) do
        if r ~= except and r.hold[name] then
            for _, section in ipairs(r.hold[name]) do
                if holds(r, section) then return r, r.all[name] end
            end
        end
    end
    local head = self:current()
    if head and head ~= except and head.throwing and head.all[name] then return head, head.all[name] end
    return nil
end

-- the route the signal lights for, or would light for
function Interlocking:routeFrom(signal)
    for _, r in ipairs(self.routes) do
        if r.from == signal and not r.passed then return r end
    end
    return nil
end

---------------------------------------------------------------------------------------------------
-- a chosen route

local function shuntSignal(self, name)
    local s = self.signals[name]
    if not s then return false end
    if s.kind == "shunting" then return true end
    if s.kind == "expect" then return false end
    return not s.valid or s.valid.stujposundov or s.valid.posundov or false
end

function Interlocking:canStart(kind, name)
    local s = self.signals[name]
    if not s or s.kind == "expect" or not s.dir then return false end
    if kind == "PC" then return shuntSignal(self, name) end
    return s.kind ~= "shunting"
end

function Interlocking:accepts(kind)
    if kind == "PC" then return function(k) return k ~= "expect" end end
    return route.isTrainSignal
end

-- Finds the way of a route: target = {signal = name} or {x = , y = }; via = variant points {{x, y}, ...}.
function Interlocking:findWay(kind, from, target, via)
    local opts = {accept = self:accepts(kind), via = via, isTrack = function(x, y)
        local section = self.layout.byId[self.layout.cellSection[route.key(x, y)] or ""]
        return section ~= nil and section.type == "kolej"
    end}
    if target.signal then return route.findPath(self.graph, from, target.signal, opts) end
    return route.findPathThroughPoint(self.graph, from, target.x, target.y, opts)
end

-- Makes a route of the way found; returns it, or nil and why not.
function Interlocking:makeRoute(kind, from, way)
    local graph, layout = self.graph, self.layout
    local entrance, exit = graph.signalsByName[from], graph.signalsByName[way.exitName]
    local r = {kind = kind, from = from, exit = way.exitName, cells = way.cells, switches = way.switches,
        id = self.nextId, status = WAITING, state = {}, units = {}, hold = {}, all = {}, crossings = {}, passes = {},
        prepared = {}, crossed = {}, acked = {}}
    self.nextId = self.nextId + 1
    local dir = way.arrivalDir

    -- An exit reached against its facing only marks the track behind it: the route goes on over that track up to
    -- the signal at its far end. A line track is not a part of the route.
    -- (A track with no signal at its end: the train stops there like at a buffer stop.)
    local markerIndex = #r.cells
    if exit then
        local nextName, why, walked = route.nextSignal(graph, exit.x, exit.y, dir, kind == "PC" and self:accepts("PC") or nil)
        r.nextName, r.nextWhy = nextName, why
        if exit.dir ~= dir and why ~= "end" then
            for _, c in ipairs(walked) do r.cells[#r.cells + 1] = c end
        end
        r.exitLine = why == "end" and exit.dir ~= dir
    else
        r.nextWhy = "buffer"
        r.exitPoint = {x = r.cells[markerIndex].x, y = r.cells[markerIndex].y}
        r.exit = "@" .. route.key(r.exitPoint.x, r.exitPoint.y)
    end

    local along = route.sectionsAlong(layout, r.cells)
    local first = r.cells[2] or r.cells[1]
    r.before = route.sectionBefore(graph, layout, entrance.x, entrance.y,
        route.dirFromVector(first.x - entrance.x, first.y - entrance.y) or entrance.dir)
    if #along == 0 then return nil, "mezi návěstidly není kolejový úsek" end
    local place = {}
    for _, part in ipairs(along) do
        if not place[part.id] then
            r.units[#r.units + 1] = part.id
            place[part.id] = part
        end
    end
    local last = layout.byId[r.units[#r.units]]
    if not exit or (last.type == "kolej" and not r.exitLine) then r.target = self:sectionName(last.id) else r.target = self:shortName(r.exit) end
    if kind == "PC" and #r.units > 1 then
        -- the target of a shunting route may be occupied, it is locked but does not count as a section to run through
        r.goal = table.remove(r.units)
    elseif kind == "PC" then
        r.direct = true
    end
    if r.exitLine then
        local n = #r.cells
        local vec = route.DIRS[dir]
        local x, y = r.cells[n].x, r.cells[n].y
        r.beyond = layout.cellSection[route.key(x + vec.dx, y + vec.dy)]
    end

    -- the switches, those of the way and those protecting its flank, and the sections whose lock holds them
    local flank = route.flankSwitches(graph, layout, way.switches)
    for i, c in ipairs(r.cells) do
        local cell = graph.cells[route.key(c.x, c.y)]
        if cell and cell.kind == "switch" then
            local list = {}
            for _, part in ipairs(along) do
                local touches
                if part.link then touches = part.from <= i and part.to + 1 >= i
                else touches = part.from <= i + 1 and part.to >= i - 1 end
                if touches and not indexOf(list, part.id) then list[#list + 1] = part.id end
            end
            r.hold[cell.name] = #list > 0 and list or r.units
            r.all[cell.name] = way.switches[cell.name]
        elseif cell and cell.kind == "crossing" then
            local section = layout.cellSection[route.key(c.x, c.y)]
            r.crossings[#r.crossings + 1] = {name = cell.name, section = section, at = indexOf(r.units, section) or #r.units}
        end
    end
    r.flank = {}
    for name, f in pairs(flank) do
        r.flank[name] = f.icon
        r.all[name] = f.icon
        r.hold[name] = r.hold[f.of] or r.units
    end

    -- the signals the route passes in their own direction (a composed route)
    for _, p in ipairs(route.signalsAlongRoute(graph, r)) do
        local s = graph.signalsByName[p.name]
        local valid
        if kind == "PC" then valid = shuntSignal(self, p.name) else valid = route.isTrainSignal(s.kind) end
        if p.index < #r.cells and p.index <= markerIndex and p.name ~= r.exit and p.travelDir == s.dir and valid then
            local after = #r.units
            for i, id in ipairs(r.units) do
                if place[id].from >= p.index then after = i break end
            end
            r.passes[#r.passes + 1] = {name = p.name, index = p.index, unit = after}
        end
    end
    return r
end

-- Puts a route into the queue; returns it, or nil and why not.
function Interlocking:choose(kind, from, target, via)
    if not self:canStart(kind, from) then return nil, "od návěstidla " .. from .. " takovou cestu postavit nelze" end
    if #self.queue >= Interlocking.QUEUE_SIZE then return nil, "zásobník povelů je plný" end
    local way = self:findWay(kind, from, target, via)
    if not way then return nil, "volená cesta neexistuje" end
    local r, why = self:makeRoute(kind, from, way)
    if not r then return nil, why end
    for _, other in ipairs(self.routes) do
        if other.from == from and not other.passed and other.exit == r.exit and other.kind == kind then
            return nil, "cesta je již postavena"
        end
    end
    if self.mode == "PV" then
        r.priority = true
        table.insert(self.queue, 1, r)
    else
        self.queue[#self.queue + 1] = r
    end
    return r
end

-- the command being executed now
function Interlocking:current()
    local head = self.queue[1]
    if not head or self.editing or (self.mode == "PV" and not head.priority) then return nil end
    return head
end

function Interlocking:dropFromQueue(r)
    local i = indexOf(self.queue, r)
    if i then table.remove(self.queue, i) end
    return i ~= nil
end

-- What the operator has to take note of before the route is set (labels, closures), in the order of the JOP.
function Interlocking:warnings(r)
    local tags, closures = {}, {}
    local function look(key, name)
        if self.tags[key] then tags[#tags + 1] = "ŠTÍTEK " .. name .. " " .. self.tags[key] end
        if self.closures[key] then closures[#closures + 1] = "VÝLUKA " .. name end
    end
    look("S:" .. r.from, self:shortName(r.from))
    for _, id in ipairs(r.units) do look("K:" .. id, self:sectionName(id)) end
    if r.goal then look("K:" .. r.goal, self:sectionName(r.goal)) end
    for _, name in ipairs(sortedKeys(r.switches)) do look("V:" .. name, self:switchName(name)) end
    for _, c in ipairs(r.crossings) do look("P:" .. c.name, c.name) end
    for _, c in ipairs(closures) do tags[#tags + 1] = c end
    return tags
end

-- Why the route cannot lock now (but for the positions of its switches): a short text, and true when the operator
-- has to act (yellow in the queue) or false when it only waits (grey).
function Interlocking:obstacle(r)
    if self.lost then return "ZTRÁTA KOLEJOVÝCH OBVODŮ", false end
    if self.blocked[r.from] then return self:shortName(r.from) .. " ZAM", true end
    for _, id in ipairs(r.units) do
        if self:occ(id) and not r.direct then return self:sectionName(id) .. " OBS", false end
        if self:lockOf(id, r) then return self:sectionName(id) .. " ZÁVĚR", false end
    end
    if r.goal and self:lockOf(r.goal, r) then return self:sectionName(r.goal) .. " ZÁVĚR", false end
    for name, icon in pairs(r.all) do
        local s = self.switches[name]
        local other, held = self:switchHeld(name, r)
        if other and held ~= icon then return "V" .. self:switchName(name) .. " ZÁVĚR", false end
        if s then
            local inPosition = self:switchIcon(name) == icon and s.target == nil
            if not inPosition and s.locked then return "V" .. self:switchName(name) .. " ZAV", true end
            if not inPosition and self:switchOccupied(name) then return "V" .. self:switchName(name) .. " OBS", false end
        end
    end
    for _, text in ipairs(self:warnings(r)) do
        if not r.acked[text] then return text, true, true end
    end
    return nil
end

-- the operator took note of the blocking condition (left click on it in the queue)
function Interlocking:acknowledge()
    local r = self:current()
    if not r then return false end
    local text, _, canAck = self:obstacle(r)
    if not text or not canAck then return false end
    r.acked[text] = true
    self:log("obsluha", self:routeName(r) .. ": potvrzeno " .. text)
    return true
end

---------------------------------------------------------------------------------------------------
-- switches

-- the icon the switch shows (its last known position)
function Interlocking:switchIcon(name)
    local s = self.switches[name]
    return s and (s.toggled and s.iconToggled or s.iconDefault)
end

local function throw(self, s, toggled)
    s.target = toggled
    s.till = self.time + THROW_TIME
    s.lost = nil
    self.world.setSwitch(s.name, toggled)
end

function Interlocking:switchReady(name, icon)
    local s = self.switches[name]
    return s == nil or (s.target == nil and not s.lost and self:switchIcon(name) == icon)
end

-- S+ / S-, emergency = NS+ / NS- (does not look at the occupancy); returns nil when it goes, else why not
function Interlocking:throwSwitch(name, toggled, emergency)
    local s = self.switches[name]
    if not s then return "neznámá výhybka" end
    local label = "výhybka " .. self:switchName(name)
    if self:switchHeld(name) then return label .. " je v závěru jízdní cesty" end
    if s.locked then return label .. " je uzamčena (ZAV)" end
    if not emergency and self.lost then return "ztráta kolejových obvodů, " .. label .. " jde přestavit jen nouzově (NS)" end
    if not emergency and self:switchOccupied(name) then return label .. " je obsazena" end
    if s.toggled == toggled and s.target == nil and not s.lost and self.world.switchPosition(name) ~= nil then return nil end
    throw(self, s, toggled)
    self:log("výhybka", (emergency and "NS" or "S") .. (toggled and "- " or "+ ") .. self:switchName(name))
    return nil
end

function Interlocking:stepSwitches()
    for _, name in ipairs(self.switchOrder) do
        local s = self.switches[name]
        local real = self.world.switchPosition(name)
        if s.target ~= nil then
            if (real == nil and self.time >= s.till) or real == s.target then
                s.toggled, s.target, s.lost = s.target, nil, nil
            elseif self.time >= s.till + THROW_TIME and not s.lost then
                -- the detector says it did not go over
                s.lost = true
                self:log("porucha", "výhybka " .. self:switchName(name) .. " nedosáhla koncové polohy")
            end
        elseif real ~= nil and real ~= s.toggled then
            -- thrown by somebody else (a lever, redstone)
            s.toggled = real
            local r = self:switchHeld(name)
            if r and r.all[name] ~= self:switchIcon(name) then
                s.lost = true
                self:log("porucha", "výhybka " .. self:switchName(name) .. " přestavena v závěru jízdní cesty")
            else
                s.lost = nil
            end
        elseif s.lost and real ~= nil then
            local _, icon = self:switchHeld(name)
            if icon == nil or icon == self:switchIcon(name) then s.lost = nil end
        end
    end
end

---------------------------------------------------------------------------------------------------
-- setting the routes from the queue

local function lock(self, r)
    self:dropFromQueue(r)
    self.routes[#self.routes + 1] = r
    r.status = LOCKED
    r.throwing = false
    for _, id in ipairs(r.units) do r.state[id] = "z" end
    if r.goal then r.state[r.goal] = "z" end
    r.lockedAt = self.time
    r.aspectFrom = self.time + RELAY_TIME
    r.was, r.gap, r.behind, r.seen = {}, {}, {}, {}
    for i, id in ipairs(r.units) do r.was[i] = self:occ(id) == true end
    self:log("cesta", self:routeName(r) .. " v závěru")
end

function Interlocking:stepQueue()
    local r = self:current()
    if not r then return end
    local why, act, canAck = self:obstacle(r)
    r.why, r.act, r.canAck = why, act, canAck
    if why then r.throwing = false return end
    r.throwing = true
    -- nobody reports how these switches lie (no detector) and a lever could have thrown them: the command goes to all
    -- of them, also to those that should be in position
    if not r.sentAt or self.time - r.sentAt > UNDETECTED then
        r.sentAt = self.time
        for name, icon in pairs(r.all) do
            local s = self.switches[name]
            if s and s.target == nil and not s.locked and not self:switchHeld(name, r) and self.world.switchPosition(name) == nil then
                throw(self, s, icon == s.iconToggled)
            end
        end
    end
    local all = true
    for name, icon in pairs(r.all) do
        if not self:switchReady(name, icon) then
            all = false
            local s = self.switches[name]
            local toggled = icon == s.iconToggled
            if s.target ~= toggled or (s.lost and self.time >= s.till) then throw(self, s, toggled) end
        end
    end
    if all then
        lock(self, r)
        if self.mode == "PV" and r.priority then r.priority = nil end
    end
end

---------------------------------------------------------------------------------------------------
-- a locked route: its signal, the train in it, its release

function Interlocking:switchesReady(r)
    for name, icon in pairs(r.all) do
        for _, section in ipairs(r.hold[name]) do
            if holds(r, section) then
                if not self:switchReady(name, icon) then return false end
                break
            end
        end
    end
    return true
end

-- {bool} by the index of the unit. A section without a detector counts as occupied for a while after the train left the
-- one before it (passed the signal), until the train is seen further on. Those far ahead of the train are free.
local function occupiedUnits(self, r)
    local obs = {}
    for i, id in ipairs(r.units) do
        local now = self:occ(id)
        obs[i] = now == true
        if now == nil and r.passed then
            local reached = false
            for j = i + 1, #r.units do
                if self:occ(r.units[j]) ~= nil and r.state[r.units[j]] ~= "z" then reached = true end
            end
            if not reached and not r.gap[i] then
                local previous = r.units[i - 1]
                local into
                if not previous then into = true
                elseif self:occ(previous) == nil then into = r.gap[i - 1] ~= nil
                else into = r.state[previous] ~= "z" and not self:occ(previous) end
                if into then r.gap[i] = self.time end
            end
            obs[i] = not reached and r.gap[i] ~= nil and self.time - r.gap[i] < UNDETECTED
        end
    end
    return obs
end

local function dropAspect(self, r, why)
    if not r.aspect then return end
    r.aspect = false
    r.dropped = true
    if why then self:log("návěst", r.from .. " Stůj: " .. why) end
end

local function moveNumber(self, r, id)
    if not r.train then
        local from = r.before
        if from and self.numbers[from] then
            r.train, r.numberAt = self.numbers[from], from
        end
    end
    if r.train and self.numbers[id] ~= r.train then
        if r.numberAt and self.numbers[r.numberAt] == r.train then self.numbers[r.numberAt] = nil end
        self.numbers[id], r.numberAt = r.train, id
    end
end

local function passed(self, r)
    if r.passed then return end
    r.passed, r.passedAt = true, self.time
    if r.kind == "VC" then r.aspect = false end
    self.pn[r.from] = nil
end

local function finish(self, r, released)
    local i = indexOf(self.routes, r)
    if i then table.remove(self.routes, i) end
    for _, list in pairs(self.timers) do
        for j = #list, 1, -1 do
            if list[j].route == r then table.remove(list, j) end
        end
    end
    if r.exitLine and r.train and r.numberAt and self.numbers[r.numberAt] == r.train then
        self.numbers[r.numberAt] = nil
        if r.beyond then self.numbers[r.beyond] = r.train end
    end
    self:log("cesta", self:routeName(r) .. (released and " zrušena" or " projeta"))
    if r.auto and not released then
        -- AB: the automatic signal sets its route again behind every train
        local way = self:findWay(r.kind, r.from, r.exitPoint or {signal = r.exit}, r.via)
        local again = way and self:makeRoute(r.kind, r.from, way)
        if again then
            again.auto = true
            self.queue[#self.queue + 1] = again
        end
    end
end

local function released(r)
    for _, state in pairs(r.state) do
        if state ~= "x" then return false end
    end
    return true
end

-- The train passed the signal: seen on the zone a few rails behind it, else it came from the section before the signal into
-- the first watched section of the route (or right into the next one: a short section, a quick train).
local function watchSignal(self, r)
    local zone = nil
    if r.kind == "VC" then zone = self:occ("N:" .. r.from) end
    local watched, second             -- the first two watched sections
    local front, ahead                -- the first and the last one occupied
    local fresh = false               -- the first one was occupied just now
    for i, id in ipairs(r.units) do
        local now = self:occ(id)
        if now ~= nil then
            if not watched then watched = i elseif not second then second = i end
        end
        if now then
            if not front then front, fresh = i, not r.was[i] end
            ahead = i
        end
        r.was[i] = now == true
    end
    if r.passed then return end
    if front ~= 1 then r.entering = nil end
    -- the train may be a while in the sections nobody watches
    local seen = r.before and self.seenAt[r.before]
    local function left(gap)
        return r.before ~= nil and (recently(self, r.before) or (gap and seen ~= nil and self.time - seen < UNDETECTED))
    end
    local came = r.before == nil or self:occ(r.before) == nil or left(watched ~= nil and watched > 1)
    if zone then
        passed(self, r)
    elseif zone == false and front == 1 then
        -- between the signal and the zone; a short train has left the section before the signal already
        if fresh and came then r.entering = true end
        if r.state[r.units[1]] ~= "z" and ahead > 1 then passed(self, r) end
    elseif zone == false and r.state[r.units[1]] ~= "z" and front then
        passed(self, r)
    elseif front and fresh and came and front == watched then
        passed(self, r)
    elseif front and fresh and front == second and ahead <= front + 1 and left(second > 2) then
        passed(self, r)
    elseif r.direct and r.aspect and r.approach and r.before and self:occ(r.before) == false then
        passed(self, r)
    end
end

local function stepLocked(self, r)
    watchSignal(self, r)
    local n = #r.units
    local obs = occupiedUnits(self, r)
    local before = r.before and self:occ(r.before) or false

    if r.kind == "VC" then
        -- an occupied section of the route drops the aspect; where the rails right behind the signal are watched, the
        -- first section does not: the signal goes to stop when the train is a few rails behind it
        local any = false
        local zone = self:occ("N:" .. r.from)
        for i = (zone ~= nil and (before or r.entering)) and 2 or 1, n do any = any or obs[i] end
        if r.aspect and any then dropAspect(self, r, "obsazený úsek v jízdní cestě") end
    elseif r.aspect then
        -- "Posun dovolen" drops when the movement left the section before the signal (or the first one behind it)
        if r.passed and (not before or (not obs[1] and not r.direct)) then r.aspect = false end
    end
    if not r.approach and r.aspect and before then r.approach = true end

    for i, id in ipairs(r.units) do
        if r.state[id] == "z" and obs[i] and not (r.direct and not r.passed) and (r.passed or i == 1 or r.state[r.units[i - 1]] ~= "z") then
            r.state[id] = "o"
            if r.passed then moveNumber(self, r, id) end
        end
    end
    -- where the rails behind a passed signal are watched too, it goes to stop when the train is there
    for k, p in ipairs(r.passes) do
        if r.passed and self:occ("N:" .. p.name) and r.state[r.units[p.unit]] ~= "z" then r.behind[k] = true end
    end
    -- a train so quick that it was never seen on a short section (or nobody watches it): touched further on. Something
    -- seen far ahead of the train is another vehicle, the sections between them stay locked.
    if r.passed then
        local last, watched = 0, 0
        for i, id in ipairs(r.units) do
            if self:occ(id) then r.seen[i] = true end
            if r.state[id] ~= "z" then
                if watched <= QUICK then
                    for k = last + 1, i - 1 do r.state[r.units[k]] = "o" end
                end
                last, watched = i, 0
            elseif self:occ(id) ~= nil then
                watched = watched + 1
            end
        end
    end
    -- the sections are released one after another behind the train
    for i, id in ipairs(r.units) do
        if r.state[id] == "o" then
            local last = i == n
            if last and r.kind == "VC" and not r.exitLine then
                -- the target track: released when the whole route before it is
                local all = true
                for j = 1, n - 1 do all = all and r.state[r.units[j]] == "x" end
                if all then r.state[id] = "x" end
            elseif not obs[i] and (last or r.state[r.units[i + 1]] ~= "z") and (i == 1 or r.state[r.units[i - 1]] == "x") then
                r.state[id] = "x"
            elseif r.direct and r.passed and before == false then
                r.state[id] = "x"
            end
        end
    end
    if r.goal and r.passed and r.state[r.units[n]] == "x" then
        r.state[r.goal] = "x"
        moveNumber(self, r, r.goal)
    end
    if released(r) then finish(self, r) end
end

---------------------------------------------------------------------------------------------------
-- level crossings

-- The crossing need not close for this route yet: the train is still far (seen by the detector), or it has gone over it.
local function crossingWaits(self, r, c)
    local state = c.section and r.state[c.section]
    if state == "x" or r.crossed[c.name] == "gone" then return true end
    if r.kind == "PC" or self.lost then return false end
    if self:occ("P:" .. c.name) then return false end
    for i = 1, c.at do
        local id = r.units[i]
        if r.state[id] ~= "z" or self:occ(id) then return false end
    end
    return r.before ~= nil and self:occ(r.before) == false and not r.passed
end

local function watchCrossed(self, r, c)
    local on = c.section and self:occ("X:" .. c.name .. "|" .. c.section)
    if on == nil or not r.passed or self.lost then return end
    if on then r.crossed[c.name] = "on"
    elseif r.crossed[c.name] == "on" then r.crossed[c.name] = "gone" end
end

function Interlocking:stepCrossings()
    local want, wanted = {}, {}
    for _, r in ipairs(self.routes) do
        if not r.timer then
            for _, c in ipairs(r.crossings) do
                watchCrossed(self, r, c)
                if crossingWaits(self, r, c) then
                    r.prepared[c.name] = true
                else
                    want[c.name] = true
                end
                wanted[c.name] = true
            end
        end
    end
    for _, name in ipairs(self.crossingOrder) do
        local c = self.crossings[name]
        c.wanted = wanted[name] or false
        local close = not c.emergencyOpen and (c.manual or want[name] or false)
        if close ~= c.closed then
            c.closed = close
            c.since = self.time
            c.fault, c.long = nil, nil
            self.world.setCrossing(name, close)
        end
        if c.closed then
            c.down = self.world.crossingClosed(name)
            if not c.down and not c.fault and self.time - c.since > ARM_FAULT then
                c.fault = true
                self:log("porucha", "přejezd " .. name .. " se neuzavřel")
            elseif c.down then
                c.fault = nil
            end
            if not c.long and self.time - c.since > CLOSED_LONG then
                c.long = true
                self:log("porucha", "přejezd " .. name .. " dlouhou dobu uzavřen")
            end
        else
            c.down = false
        end
    end
end

function Interlocking:crossingsAllow(r)
    for _, c in ipairs(r.crossings) do
        local crossing = self.crossings[c.name]
        local ready = crossing.closed and crossing.down
        if not ready and not (r.kind == "VC" and r.prepared[c.name]) then return false end
    end
    return true
end

---------------------------------------------------------------------------------------------------
-- aspects

local function speedWithSign(self, speed, nextName)
    -- a speed sign standing at the next signal limits the speed too
    local text = nextName and self.world.speedSign(nextName)
    local sign = text and tonumber(text:match("^%d+"))
    if sign and (not speed or sign < speed) then return sign end
    return speed
end

-- The k-th signal the route passes lets the train go on: nothing is in its part of the route, up to the next such signal
-- (but for the train itself, that has just touched the section behind the signal and is not at its zone yet).
local function passOpen(self, r, k)
    local at, nextPass = r.passes[k].unit, r.passes[k + 1]
    for i = at + 1, nextPass and nextPass.unit - 1 or #r.units do
        if r.state[r.units[i]] ~= "z" then return false end
    end
    local state = r.state[r.units[at]]
    if state == "z" then return true end
    return state == "o" and not r.behind[k] and self:occ("N:" .. r.passes[k].name) == false
        and at > 1 and (r.seen[at - 1] or self:occ(r.units[at - 1]) == nil) or false
end

-- the aspect of a signal of a train route: k = 0 the entrance, k = i the i-th signal the route passes
local function trainAspect(self, r, k, depth)
    local own = k == 0 and r.from or r.passes[k].name
    local from = k == 0 and 1 or r.passes[k].index
    local nextPass = r.passes[k + 1]
    local speed = route.segmentSpeed(self.graph, r, from, nextPass and nextPass.index or #r.cells)
    local nextName, nextAspect
    if nextPass then
        nextName = nextPass.name
        nextAspect = passOpen(self, r, k + 1) and trainAspect(self, r, k + 1, depth) or "stuj"
    elseif r.nextName then
        nextName = r.nextName
        nextAspect = depth > 6 and "stuj" or self:aspect(nextName, depth + 1)
    elseif r.nextWhy == "end" then
        nextAspect = "volno"     -- out to the line: nothing further to announce
    else
        nextAspect = "stuj"      -- a buffer stop, or a switch zone with no signal before it
    end
    local kind = self.signals[own].kind
    if kind == "inserted" then
        -- "Odjezdové návěstidlo dovoluje jízdu" when the signal ahead lets the train go, never a speed of its own
        return (aspects.allowsTrain(nextAspect) or nextAspect == "odjezd") and "odjezd" or "stuj"
    end
    -- a route signal (Sc, Lc) stands right before the next one: it repeats it (Opakování návěsti)
    return aspects.compose(speedWithSign(self, speed, nextName), aspects.distantFor(nextAspect),
        kind == "repeater" and nextName ~= nil, self.signals[own].valid)
end

function Interlocking:aspect(name, depth)
    if self.lost then return self.pn[name] and "pn" or "stuj" end
    depth = depth or 0
    local shunting = false
    for _, r in ipairs(self.routes) do
        if r.kind == "VC" then
            if r.from == name and r.aspect then return trainAspect(self, r, 0, depth) end
            if (r.aspect or r.passed) and not r.timer and not r.dropped then
                for k, p in ipairs(r.passes) do
                    -- behind the train the passed signals go to stop too
                    if p.name == name and passOpen(self, r, k) and self:switchesReady(r) then
                        return trainAspect(self, r, k, depth)
                    end
                end
            end
        elseif r.aspect then
            if r.from == name then shunting = true end
            for _, p in ipairs(r.passes) do
                if p.name == name and r.state[r.units[p.unit]] == "z" then shunting = true end
            end
        end
    end
    if self.pn[name] then return "pn" end
    return shunting and "posun" or "stuj"
end

function Interlocking:stepAspects()
    for _, r in ipairs(self.routes) do
        if r.aspect then
            if not self:switchesReady(r) then dropAspect(self, r, "ztráta dohledu výhybky")
            elseif not self:crossingsAllow(r) then dropAspect(self, r, "přejezd není uzavřen")
            elseif self.blocked[r.from] then dropAspect(self, r) end
        elseif not self.lost and not r.passed and not r.timer and not r.dropped and self.time >= r.aspectFrom then
            local free = true
            if not r.direct then
                for _, id in ipairs(r.units) do free = free and not self:occ(id) end
            end
            if free and self:switchesReady(r) and self:crossingsAllow(r) and not self.blocked[r.from] then
                r.aspect = true
                self:log("návěst", r.from .. (r.kind == "PC" and " Posun dovolen" or " dovoluje jízdu"))
            end
        end
    end
    -- what is new goes out to the signals
    for _, name in ipairs(self.signalOrder) do
        local s = self.signals[name]
        if s.kind ~= "expect" then s.aspect = self:aspect(name) end
    end
    for _, name in ipairs(self.signalOrder) do
        local s = self.signals[name]
        local state = self.forced[name]
        if s.kind == "expect" then
            local main = self.signals[s.main]
            s.aspect = main and aspects.distantFor(main.aspect) or "vystraha"
            if not state then state = aspects.distantState(main and main.aspect, s.valid, s.repeating) end
        elseif not state then
            state = s.kind == "shunting" and aspects.shuntState(s.aspect, s.valid) or aspects.mainState(s.aspect, s.valid)
        end
        if s.state ~= state then
            s.state = state
            s.refused = self.world.setSignal(name, state) == false
        end
    end
end

---------------------------------------------------------------------------------------------------
-- time

-- time releases: each kind measures one release after another
local function stepTimers(self)
    for seconds, list in pairs(self.timers) do
        local t = list[1]
        if t and self.lost then
            t.till = nil    -- measured from the start once the track is seen again
        elseif t then
            t.till = t.till or self.time + seconds
            if self.time >= t.till then
                table.remove(list, 1)
                local r = t.route
                for id, state in pairs(r.state) do
                    if state == "z" and (not self:occ(id) or id == r.goal or r.direct) then r.state[id] = "x" end
                end
                r.timer = nil
                r.cancelled = true
                if released(r) then finish(self, r, true) end
            end
        end
    end
    if self.emergency and self.time >= self.emergency.till then
        local chosen = self.emergency.sections
        self.emergency = nil
        for i = #self.routes, 1, -1 do
            local r = self.routes[i]
            for _, id in ipairs(chosen) do
                if r.state[id] then r.state[id] = "x" end
            end
            if released(r) then finish(self, r, true) end
        end
        self:log("porucha", "nouzové rušení závěrů provedeno")
    end
    for name, till in pairs(self.pn) do
        if self.time >= till or self:occ("N:" .. name) then self.pn[name] = nil end
    end
end

-- how long the release of the route takes yet (nil = not running, or it waits for another one)
function Interlocking:timeLeft(r)
    if not r.timer then return nil end
    for _, t in ipairs(self.timers[r.timer]) do
        if t.route == r then return t.till and math.max(0, t.till - self.time) or r.timer end
    end
    return nil
end

function Interlocking:advance()
    for i = #self.routes, 1, -1 do
        local r = self.routes[i]
        if r and not self.lost then stepLocked(self, r) end
    end
    self:stepCrossings()
    self:stepAspects()
end

function Interlocking:step()
    self.time = self.world.now()
    stepTimers(self)
    self:stepSwitches()
    self:stepQueue()
    self:advance()
end

---------------------------------------------------------------------------------------------------
-- commands of the operator (nil = done, else why not)

-- STUJ: the signal to stop, the route stays locked
function Interlocking:stop(name)
    self.forced[name] = nil
    self.pn[name] = nil
    local r = self:routeFrom(name)
    if r then
        r.aspect, r.dropped = false, true
        r.auto = nil
    end
    self:log("obsluha", "STUJ " .. name)
    return nil
end

-- DN: the signal of a locked route that dropped lights again
function Interlocking:allow(name)
    local r = self:routeFrom(name)
    if not r then return "od návěstidla není postavena jízdní cesta" end
    if r.timer or r.cancelled then return "jízdní cesta se ruší" end
    if self.lost then return "ztráta kolejových obvodů" end
    r.dropped = nil
    r.aspectFrom = self.time
    self:log("obsluha", "DN " .. name)
    return nil
end

-- RC: cancels the route from the signal
function Interlocking:cancel(name)
    for i = #self.queue, 1, -1 do
        if self.queue[i].from == name then
            table.remove(self.queue, i)
            self:log("obsluha", "RC " .. name .. " (ze zásobníku)")
            return nil
        end
    end
    local r = self:routeFrom(name)
    if not r then
        for _, other in ipairs(self.routes) do
            if other.from == name then return "vlak je v jízdní cestě, zbytek závěru zrušte NUZ" end
        end
        return "od návěstidla není postavena jízdní cesta"
    end
    if r.timer then return "jízdní cesta se už ruší" end
    r.aspect, r.dropped = false, true
    r.auto = nil
    r.timer = r.approach and (r.kind == "PC" and T_SHUNT or T_TRAIN) or T_FREE
    table.insert(self.timers[r.timer], {route = r})
    self:log("obsluha", "RC " .. self:routeName(r) .. ", výdrž " .. r.timer .. " s")
    return nil
end

function Interlocking:setAuto(name, on)
    local r = self:routeFrom(name)
    if not r or r.kind ~= "VC" then return "automatickou blokádu lze zavést jen s postavenou vlakovou cestou" end
    r.auto = on or nil
    self:log("obsluha", (on and "AB> " or "AB< ") .. name)
    return nil
end

function Interlocking:block(name, on)
    self.blocked[name] = on or nil
    self:log("obsluha", (on and "ZAM> " or "ZAM< ") .. name)
    return nil
end

-- What is not fulfilled for a calling-on signal, for the text list the operator confirms.
function Interlocking:callingOnConditions(name)
    local list = {}
    if self.lost then list[1] = "ztráta kolejových obvodů, volnost cesty není známa" end
    local r = self:routeFrom(name)
    if not r then
        list[#list + 1] = "není postavena jízdní cesta od návěstidla " .. self:shortName(name)
        local s = self.signals[name]
        if s and s.dir then
            local _, _, walked = route.nextSignal(self.graph, s.x + route.DIRS[s.dir].dx, s.y + route.DIRS[s.dir].dy, s.dir)
            for _, part in ipairs(route.sectionsAlong(self.layout, walked)) do
                if self:occ(part.id) then list[#list + 1] = "úsek " .. self:sectionName(part.id) .. " je obsazen" end
            end
        end
        return list
    end
    for _, id in ipairs(r.units) do
        if self:occ(id) then list[#list + 1] = "úsek " .. self:sectionName(id) .. " je obsazen" end
    end
    for switch, icon in pairs(r.all) do
        if not self:switchReady(switch, icon) then list[#list + 1] = "výhybka " .. self:switchName(switch) .. " nemá kontrolu polohy" end
    end
    for _, c in ipairs(r.crossings) do
        if not (self.crossings[c.name].closed and self.crossings[c.name].down) then list[#list + 1] = "přejezd " .. c.name .. " není uzavřen" end
    end
    return list
end

function Interlocking:callOn(name)
    local s = self.signals[name]
    if not s or s.kind == "expect" or s.kind == "shunting" then return "návěstidlo nemá přivolávací návěst" end
    if s.valid and not s.valid.pn then return "návěstidlo nemá přivolávací návěst" end
    if aspects.allowsTrain(s.aspect) then return "návěstidlo dovoluje jízdu" end
    self.pn[name] = self.time + PN_TIME
    self:log("obsluha", "PN " .. name)
    return nil
end

function Interlocking:prolongCallOn(name)
    if not self.pn[name] then return "přivolávací návěst nesvítí" end
    self.pn[name] = math.min(self.pn[name] + 60, self.time + PN_MAX)
    self:log("obsluha", "PPN " .. name)
    return nil
end

-- NUZ: the chosen sections are released after 3 min
function Interlocking:emergencyRelease()
    if self.emergency then return "nouzové rušení závěrů již běží" end
    local sections = sortedKeys(self.releaseChoice)
    if #sections == 0 then return "nejsou vybrány úseky (NUZ> v menu úseku)" end
    self.emergency = {sections = sections, till = self.time + T_EMERGENCY}
    self.releaseChoice = {}
    local names = {}
    for i, id in ipairs(sections) do names[i] = self:sectionName(id) end
    self:log("obsluha", "NUZ " .. table.concat(names, " "))
    return nil
end

function Interlocking:closeCrossing(name, on)
    self.crossings[name].manual = on or nil
    if on then self.crossings[name].emergencyOpen = nil end
    self:log("obsluha", (on and "UZ> " or "UZ< ") .. name)
    return nil
end

function Interlocking:openCrossing(name, on)
    self.crossings[name].emergencyOpen = on or nil
    if on then self.crossings[name].manual = nil end
    self:log("obsluha", (on and "NOT> " or "NOT< ") .. name)
    return nil
end

function Interlocking:lockSwitch(name, on)
    self.switches[name].locked = on or nil
    self:log("obsluha", (on and "ZAV> " or "ZAV< ") .. self:switchName(name))
    return nil
end

-- the state of a signal set by hand (maintenance); nil gives it back to the interlocking
function Interlocking:force(name, state)
    self.forced[name] = state
    self:log("obsluha", "ruční návěst " .. name .. ": " .. (state or "zrušena"))
    return nil
end

---------------------------------------------------------------------------------------------------
-- what stays over a restart: train numbers, labels, closures, blocked signals and switches

function Interlocking:save()
    local switches = {}
    for name, s in pairs(self.switches) do
        if s.locked then switches[name] = true end
    end
    return {numbers = self.numbers, tags = self.tags, closures = self.closures, blocked = self.blocked, locked = switches}
end

function Interlocking:load(data)
    if type(data) ~= "table" then return end
    for id, number in pairs(data.numbers or {}) do
        if self.layout.byId[id] then self.numbers[id] = tostring(number) end
    end
    for k, text in pairs(data.tags or {}) do self.tags[k] = tostring(text) end
    for k in pairs(data.closures or {}) do self.closures[k] = true end
    for name in pairs(data.blocked or {}) do
        if self.signals[name] then self.blocked[name] = true end
    end
    for name in pairs(data.locked or {}) do
        if self.switches[name] then self.switches[name].locked = true end
    end
end

return Interlocking
