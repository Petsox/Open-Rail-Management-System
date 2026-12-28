-- The blocks of SignalCraft-Integrations on the network of the computer: digital controllers and the detector.
local component = require("component")
local computer = require("computer")
local utils = require("utils")

local controllers = {}
local addresses = {}

local TYPES = {
    Signals = "signalcraft_controller",                 -- Digital Controller
    Switches = "signalcraft_universal_controller",      -- Universal Digital Controller
    Crossings = "signalcraft_crossing_controller",      -- Digital Crossing Controller
    Detectors = "signalcraft_detector",                 -- Digital Detector (track circuits), optional
}

local function connect(name)
    addresses[name], controllers[name] = nil, nil
    for address in component.list(TYPES[name], true) do
        local proxy = component.proxy(address)
        if proxy and proxy.getControllerName() == name then
            addresses[name], controllers[name] = address, proxy
            return true
        end
    end
    return false
end

for name in pairs(TYPES) do connect(name) end

function controllers.isConnected(name)
    return addresses[name] ~= nil
end

function controllers.address(name)
    return addresses[name]
end

-- a component was added or removed; returns the name of the controller it concerns
function controllers.changed(address, componentType)
    for name, t in pairs(TYPES) do
        if t == componentType and (addresses[name] == nil or addresses[name] == address) then
            connect(name)
            return name
        end
    end
    return nil
end

function controllers.printTable()
    for name in pairs(TYPES) do
        print(name)
        print(addresses[name] or "NotConnected")
    end
end

-- a call that cannot stop ORMS: a block may disappear at any time
local function call(name, method, ...)
    local controller = controllers[name]
    if not controller then return nil end
    local result = table.pack(pcall(controller[method], ...))
    if not result[1] then return nil end
    return table.unpack(result, 2, result.n)
end
controllers.call = call

---------------------------------------------------------------------------------------------------
-- the world of the interlocking (see interlocking.lua)

function controllers.world(config)
    local world = {positions = {}}
    local switches = {}
    for _, s in pairs(config.Switches or {}) do switches[s[5]] = s end
    local crossingNames, signalNames, signalNamesTill
    local signs = {}

    function world.now() return computer.uptime() end

    -- what was read from the controllers is forgotten (another one was connected)
    function world.reset() crossingNames, signalNames, signs = nil, nil, {} end

    local function readNames(controller, method)
        local set = {}
        local names = call(controller, method)
        for _, name in pairs(type(names) == "table" and names or {}) do set[name] = true end
        return set
    end

    function world.setSwitch(name, toggled)
        call("Switches", "setActive", name, utils.switchActivateState(switches[name], toggled))
    end

    -- the real position seen by the detector, nil without it
    function world.switchPosition(name)
        local activated = world.positions[name]
        if activated == nil then return nil end
        return utils.switchActivateState(switches[name], activated)
    end

    function world.readSwitches()
        world.positions = call("Detectors", "getSwitches") or {}
    end

    function world.setCrossing(name, closed)
        call("Crossings", "activate", name, closed)
    end

    -- a crossing that is not in the world (or no controller) cannot hold the signals at stop
    function world.crossingClosed(name)
        if not controllers.Crossings then return true end
        if not crossingNames then
            crossingNames = readNames("Crossings", "getReceiverNames")
        end
        if not crossingNames[name] then return true end
        return call("Crossings", "isArmDownFor", name) == true
    end

    -- false when the signal is there and cannot show the state, or is not there at all
    function world.setSignal(name, state)
        if not controllers.Signals then return true end
        return call("Signals", "setState", name, state) ~= false
    end

    -- the states the signal can show; none when it is not in the world (the controller would answer with all there are)
    function world.stateList(name)
        if not signalNames or computer.uptime() > signalNamesTill then
            signalNames, signalNamesTill = readNames("Signals", "getSignalNames"), computer.uptime() + 5
        end
        local list = {}
        if not signalNames[name] then return list end
        local states = call("Signals", "getValidStatesForSignal", name)
        for _, state in ipairs(type(states) == "table" and states or {}) do list[#list + 1] = tostring(state) end
        return list
    end

    -- set of the states in small letters (older versions list them as e.g. "Odnavdovjizdu"), nil = not known
    function world.validStates(name)
        local list = world.stateList(name)
        if #list == 0 then return nil end
        local set = {}
        for _, state in ipairs(list) do set[state:lower()] = true end
        return set
    end

    function world.speedSign(name)
        local sign = signs[name]
        if not sign or computer.uptime() > sign.till then
            local has, text = call("Signals", "getSpeedSignText", name)
            sign = {text = has and text and tostring(text) or nil, till = computer.uptime() + 10}
            signs[name] = sign
        end
        return sign.text
    end

    return world
end

return controllers
