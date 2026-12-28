-- Open Rail Management System: starts the interlocking (interlocking.lua) and its screen (jop.lua), passes the events
-- of the computer to them.
local component = require("component")
local computer = require("computer")
local event = require("event")
local filesystem = require("filesystem")
local term = require("term")
local json = require("json")

-- OpenOS keeps loaded files until a restart of the computer: a changed config.lua or an update would not be seen
for _, name in ipairs({"config", "controllers", "utils", "route", "aspects", "interlocking", "jop"}) do
    package.loaded[name] = nil
end

local config = require("config")
if type(config) ~= "table" or not config.Tracks then
    config = type(Config) == "table" and Config or nil
end
if not config or not config.Tracks then
    io.stderr:write("V config.lua není kolejiště / there is no layout in config.lua.\n")
    io.stderr:write("ORMS Layout Generator: https://petsox.github.io/ORMS-Layout-Generator-Web-Edition/\n")
    return
end

for _, name in ipairs({"aspects", "interlocking", "jop"}) do
    -- an updater older than these files does not know them yet; it has updated itself just now
    if not package.searchpath(name, package.path) then
        io.stderr:write("Chybí " .. name .. ".lua: spusťte aktualizaci ještě jednou (/home/orms/updater.lua).\n")
        return
    end
end

local utils = require("utils")
local controllers = require("controllers")
local GUI = require("grapes.GUI")
local screen = require("grapes.Screen")
local Interlocking = require("interlocking")
local jop = require("jop")

local FOLDER = "/home/orms/"
local STATE_FILE, STATION_FILE = FOLDER .. "state.json", FOLDER .. "station.json"
local TICK, POLL = 0.25, 1

local world = controllers.world(config)
local settings = {switchNames = true, signalNames = true, trainNumbers = true, menuTexts = true, sequence = true, sound = false}

---------------------------------------------------------------------------------------------------
-- the exact time: the game knows only its own, the real one is in the time stamp of a file just written

local clock = {offset = nil}
function clock.read()
    local path = FOLDER .. ".time"
    local ok, stamp = pcall(function()
        utils.writeFile(path, "")
        local t = filesystem.lastModified(path)
        filesystem.remove(path)
        return t
    end)
    if not ok or type(stamp) ~= "number" then return end
    if stamp > 1e11 then stamp = stamp / 1000 end
    if stamp > 1e9 then clock.offset = stamp - computer.uptime() end
end
function clock.text()
    if clock.offset then return utils.czechTime(clock.offset + computer.uptime()) end
    return os.date("%d.%m.%Y %H:%M:%S")
end
clock.read()

---------------------------------------------------------------------------------------------------

local view
local log = {}
local ilk = Interlocking.new({config = config, world = world, log = function(kind, text)
    if view then view:log(clock.text(), kind, text) else log[#log + 1] = {kind, text} end
end})

local saved
do
    local ok, data = pcall(function() return json.decode(utils.readFile(STATE_FILE) or "") end)
    saved = ok and type(data) == "table" and data or {}
    ilk:load(saved.station)
    for key, value in pairs(saved.settings or {}) do
        if type(settings[key]) == type(value) then settings[key] = value end
    end
end

local savedText
local function save()
    local ok, text = pcall(json.encode, {settings = settings, station = ilk:save()})
    if ok and text ~= savedText then
        savedText = text
        utils.writeFile(STATE_FILE, text)
    end
end

---------------------------------------------------------------------------------------------------
-- the detector

local detector = {had = controllers.isConnected("Detectors")}

function detector.state()
    if controllers.isConnected("Detectors") then return next(ilk.occupied) and "ok" or nil end
    return detector.had and "lost" or nil
end

function detector.lose()
    world.positions = {}
    ilk:lose()
end

function detector.poll()
    if not controllers.isConnected("Detectors") then return end
    local states = controllers.call("Detectors", "getStates")
    if not states then return detector.lose() end
    ilk:setOccupancy(states)
    world.readSwitches()
end

local PROBLEMS = {
    switch = "nenalezena výhybka", section = "úsek bez kolejí:", far = "daleko od své koleje:",
    signal = "nepřipojené návěstidlo, hranice úseku je jen odhad:", chain = "kolej ve světě nevede, kam má podle stanice:",
    noSignals = "bez výhybek jsou potřeba aspoň dvě připojená návěstidla:",
}

function detector.scan()
    if not controllers.isConnected("Detectors") then return false, "digitální detektor (Detectors) není připojen" end
    local found, problems = controllers.call("Detectors", "scan")
    if not found then return false, "detektor nemá stanici, nahrajte ji nejprve" end
    detector.poll()
    -- problems = {{kind, name}, ...}: the detector looks for the sections from the switches and signals it knows
    detector.problems = {}
    local count = 0
    for _, p in ipairs(type(problems) == "table" and problems or {}) do
        local kind, name = tostring(p[1]), tostring(p[2] or "")
        if kind == "noSwitches" then return false, "k detektoru ani k ovladači Switches není připojena žádná výhybka u koleje" end
        count = count + 1
        detector.problems[count] = (PROBLEMS[kind] or kind) .. " " .. name
    end
    local text = "nalezeno kolejových obvodů: " .. math.floor(found)
    if count > 0 then text = text .. ", problémů: " .. count .. " (Okna → Kolejové úseky)" end
    return true, text
end

-- station.json from the generator, copied next to config.lua, tells the detector where the sections are
function detector.load()
    if not controllers.isConnected("Detectors") then return false, "digitální detektor (Detectors) není připojen" end
    local text = utils.readFile(STATION_FILE)
    if not text then return false, "chybí soubor " .. STATION_FILE .. " (stáhněte ho z generátoru)" end
    local ok, errors = controllers.call("Detectors", "loadStation", text)
    if not ok then
        local first = type(errors) == "table" and (errors[1] or select(2, next(errors))) or errors
        return false, "stanice nejde načíst: " .. tostring(first or "neznámá chyba")
    end
    return detector.scan()
end

function detector.windowLines()
    if not controllers.isConnected("Detectors") then
        return {{detector.had and "Digitální detektor přestal odpovídat." or "Není připojen digitální detektor (blok Digital Detector).", 0xCC0000}, {""}}
    end
    local id, name = controllers.call("Detectors", "getStationName")
    local lines = {{id and "Stanice v detektoru: " .. tostring(name or id) or "Detektor nemá stanici, kolejové obvody jsou jen ruční.", 0x3366CC}}
    for _, problem in ipairs(detector.problems or {}) do lines[#lines + 1] = {problem, 0xCC0000} end
    lines[#lines + 1] = {""}
    return lines
end

---------------------------------------------------------------------------------------------------
-- first state: signals to stop, crossings open; the switches stay where the detector sees them, without it they go to
-- the default position (nobody knows how they lie)

detector.poll()
controllers.call("Signals", "setMostRestrictiveOnAll")
controllers.call("Crossings", "activateAll", false)
for _, name in ipairs(ilk.switchOrder) do
    local real = world.switchPosition(name)
    if real ~= nil then ilk.switches[name].toggled = real
    elseif not ilk.switches[name].locked then world.setSwitch(name, false) end
end
if controllers.isConnected("Detectors") and not controllers.call("Detectors", "getStationName") and utils.readFile(STATION_FILE) then
    local ok, text = detector.load()
    log[#log + 1] = {ok and "detektor" or "porucha", text}
end

local quit = false
local function finish()
    save()
    controllers.call("Signals", "setMostRestrictiveOnAll")
    controllers.call("Crossings", "activateAll", false)
    quit = true
    view.workspace:stop()
end

view = jop.new({
    ilk = ilk, config = config, name = tostring(config.Name or "STANICE"), settings = settings, clock = clock.text,
    detector = detector, states = world.stateList, onQuit = finish, onSettings = save,
})
for _, e in ipairs(log) do view:log(clock.text(), e[1], e[2]) end
for _, name in ipairs({"Signals", "Switches", "Crossings"}) do
    if not controllers.isConnected(name) then view:log(clock.text(), "porucha", "není připojen ovladač " .. name) end
end

---------------------------------------------------------------------------------------------------
-- events

local lastTick, lastPoll, lastSave, lastClock = 0, 0, computer.uptime(), computer.uptime()

local function tick(now)
    lastTick = now
    if now - lastPoll >= POLL then
        lastPoll = now
        detector.poll()
    end
    if now - lastSave >= 10 then
        lastSave = now
        save()
        ilk:retry()
    end
    if now - lastClock >= 600 then
        lastClock = now
        clock.read()
    end
    ilk:step()
end

-- events of the station; true when it was one
local function stationEvent(e1, address, a, b)
    if e1 == "track_circuit" then
        if address == controllers.address("Detectors") then ilk:circuit(a, b) end
    elseif e1 == "track_circuits_changed" then
        if address == controllers.address("Detectors") then detector.poll() end
    elseif e1 == "switch_position" then
        if address == controllers.address("Detectors") then
            world.positions[a] = b
            ilk:step()
        end
    elseif e1 == "component_removed" or e1 == "component_added" then
        local name = controllers.changed(address, a)
        if name then
            local connected = controllers.isConnected(name)
            view:log(clock.text(), connected and "spojení" or "porucha", (connected and "připojen " or "ztráta komunikace: ") .. name)
            if name == "Detectors" then
                if connected then
                    detector.had = true
                    detector.poll()
                else
                    detector.lose()
                end
            elseif connected then
                world.reset()
                ilk:reconnected()
            end
        end
    else
        return false
    end
    return true
end

-- the libraries wait with event.sleep after a click into a menu; the events of the station must not be lost meanwhile
local originalSleep = event.sleep
event.sleep = function(time)
    local deadline = computer.uptime() + (time or 0)
    repeat
        local e = table.pack(event.pull(math.max(0, deadline - computer.uptime())))
        if e[1] then stationEvent(table.unpack(e, 1, e.n)) end
    until computer.uptime() >= deadline
end

view.workspace.eventHandler = function(_, _, e1, e2, e3, e4)
    if e1 == "key_down" then
        view:key(e3, e4)
    elseif e1 == "interrupted" then
        finish()
    else
        stationEvent(e1, e2, e3, e4)
    end
end

-- One round of the station and the screen before the workspace waits for the next event, so at least each TICK and
-- right after every click. A failed step does not stop the station: the error goes to the journal.
local start = view.workspace.start
local originalPull = event.pull
event.pull = function(...)
    local now = computer.uptime()
    if view and not quit then
        if now - lastTick >= TICK then
            local ok, err = xpcall(tick, debug.traceback, now)
            if not ok then
                view:log(clock.text(), "porucha", "chyba programu: " .. tostring(err):match("^[^\n]*"))
                utils.writeFile(FOLDER .. "error.log", tostring(err))
            end
        end
        view:tick()
    end
    return originalPull(...)
end

screen.flush()
view:draw()
local ok, err = xpcall(start, debug.traceback, view.workspace, TICK)
event.pull, event.sleep = originalPull, originalSleep
if not quit then
    -- stopped by an error or Ctrl+Alt+C: nobody watches the trains any more
    pcall(save)
    controllers.call("Signals", "setMostRestrictiveOnAll")
end
screen.flush()
component.invoke(component.list("gpu")(), "setBackground", 0x000000)
component.invoke(component.list("gpu")(), "setForeground", 0xFFFFFF)
term.clear()
if not ok and not tostring(err):find("interrupted") then io.stderr:write(tostring(err) .. "\n") end
