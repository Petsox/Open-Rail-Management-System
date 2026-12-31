-- Czech signalling logic: what a signal shows for the speed over its own stretch and for what the next signal shows,
-- and which state of a SignalCraft signal that is. The same rules (and the same names of aspects) as the
-- interlocking of SignalCraft (signalcraft.emzz: Util, Interlocking, AspectMapper), SŽ D1.
--
-- An aspect is a text: "stuj", "pn" (stop + calling-on), "posun" (shunting allowed), "odjezd" (inserted signal: the
-- departure signal ahead allows the train), or [speed][opak](volno | vystraha | ocekNN): "volno", "40vystraha",
-- "ocek60", "opakvystraha", "40opakocek40" ...
local aspects = {}

-- speeds a Czech signal can show, from the highest: 40, 60, 80 and 100 with lights and stripes, 30 with a lamp or the
-- light indicator, the others with a number on the light indicator (SignalCraft states R50..., R70..., R120...)
local SPEED_STEPS = {160, 140, 120, 100, 80, 70, 60, 50, 40, 30}
-- speeds the upper light announces
local ANNOUNCED = {100, 80, 60, 40}

-- the signal has the light indicator (one of the states with 120 km/h is among those it can show)
local function hasIndicator(valid)
    for state in pairs(valid or {}) do
        if state:match("^r120") then return true end
    end
    return false
end

-- the highest speed a signal can show that does not exceed the given one; nil = no restriction to show. Over 100 km/h
-- only a signal with the light indicator has something to show (valid = the states it can show).
function aspects.speedStep(speed, valid)
    if not speed or speed > SPEED_STEPS[1] or speed > 100 and not hasIndicator(valid) then return nil end
    for _, step in ipairs(SPEED_STEPS) do
        if step <= speed then return step end
    end
    return SPEED_STEPS[#SPEED_STEPS]
end

-- "40opakocek60" -> 40, true, "ocek60"; nil for an aspect that does not allow a train
local function parse(aspect)
    if not aspect then return nil end
    local speed, rest = aspect:match("^(%d*)(.*)$")
    local opak = rest:sub(1, 4) == "opak"
    if opak then rest = rest:sub(5) end
    if rest ~= "volno" and rest ~= "vystraha" and not rest:match("^ocek%d+$") then return nil end
    return tonumber(speed), opak, rest
end

function aspects.allowsTrain(aspect)
    local _, _, rest = parse(aspect)
    return rest ~= nil
end

-- What a signal says about the next main signal: "vystraha", "volno" or "ocekNN". The speed the next one shows
-- is announced (SŽ D1); a next signal that repeats (its own next one stands nearer than the braking distance)
-- without a limit is announced with what it repeats, the train could not brake for it from the line speed.
function aspects.distantFor(nextAspect)
    local speed, opak, rest = parse(nextAspect)
    if not rest then return "vystraha" end
    if speed then return "ocek" .. speed end
    if opak then return rest end
    return "volno"
end

-- the aspect of a main signal: speed = over its own stretch (nil = straight), distant = distantFor(next), valid = the
-- states the signal can show
function aspects.compose(speed, distant, repeating, valid)
    local step = aspects.speedStep(speed, valid)
    return (step and step or "") .. (repeating and "opak" or "") .. distant
end

---------------------------------------------------------------------------------------------------
-- aspect -> state of the SignalCraft signal. valid = set of the states the signal can show (keys in small
-- letters), nil = not known, then the exact state is used. A signal that cannot show the exact state gets the
-- closest more restrictive one, never a less restrictive one.

local function pick(valid, wanted, last)
    for _, state in ipairs(wanted) do
        if not valid or valid[state:lower()] then return state end
    end
    return last
end

-- the upper light: a speed that cannot be announced (50, 70, 120 ...) as the nearest lower one, 30 km/h as 40 (SŽ D1
-- art. 760)
local CAPITAL = {volno = "Volno", vystraha = "Vystraha"}
local function distantState(rest)
    if CAPITAL[rest] then return CAPITAL[rest] end
    local speed = tonumber(rest:sub(5)) or 0
    for _, step in ipairs(ANNOUNCED) do
        if step <= speed then return "Ocek" .. step end
    end
    return "Ocek40"
end

local function trainStates(speed, opak, rest)
    local wanted = {}
    local distant = distantState(rest)
    local function add(s) wanted[#wanted + 1] = s end
    if opak then
        -- a route signal repeating the next main one: Opak..., R40Opak...; without them as a main signal would
        if speed then
            for _, step in ipairs(SPEED_STEPS) do
                if step <= speed and (step >= 40 or step == speed) then add("R" .. step .. "Opak" .. distant) end
            end
            add("R40Opak" .. distant)
            add("R40OpakVystraha")
        else
            add("Opak" .. distant)
            add("OpakVystraha")
        end
    end
    if speed then
        for _, d in ipairs(distant == "Vystraha" and {"Vystraha"} or {distant, "Vystraha"}) do
            for _, step in ipairs(SPEED_STEPS) do
                if step <= speed then add("R" .. step .. d) end
            end
        end
    else
        add(distant)
    end
    -- without the speed light only a lower aspect is safe: the speed is shown as caution
    add("Vystraha")
    return wanted
end

-- a main, route (Sc, Lc) or inserted (VS, VL) signal
function aspects.mainState(aspect, valid)
    if aspect == nil or aspect == "stuj" then
        -- an inserted signal has no plain red: its stop is "Stůj, posun zakázán"
        return pick(valid, {"Stuj", "StujPosunZak", "PosunZak"}, "Stuj")
    elseif aspect == "odjezd" then
        return pick(valid, {"OdNavDovJizdu", "Vystraha", "Stuj"}, "Stuj")
    elseif aspect == "pn" then
        return pick(valid, {"PN", "Stuj", "StujPosunZak"}, "Stuj")
    elseif aspect == "posun" then
        return pick(valid, {"StujPosunDov", "PosunDov", "Stuj", "StujPosunZak"}, "Stuj")
    end
    local speed, opak, rest = parse(aspect)
    if not rest then return pick(valid, {"Stuj", "StujPosunZak"}, "Stuj") end
    local state = pick(valid, trainStates(speed, opak, rest))
    if state then return state end
    -- a mechanical signal (arms) has no caution: its proceed aspect; a departure signal with a white light only
    return pick(valid, {speed and "R40Volno" or "Volno", "Volno", "OdNavDovJizdu", "Stuj", "StujPosunZak"}, "Stuj")
end

function aspects.shuntState(aspect, valid)
    if aspect == "posun" then return pick(valid, {"PosunDov", "StujPosunDov"}, "PosunDov") end
    return pick(valid, {"PosunZak", "Stuj"}, "PosunZak")
end

-- A distant signal: what its main signal shows. repeating = "OPr...": "Opakování návěsti ..." (the white light
-- under the coloured one); a signal without these shows the plain ones.
function aspects.distantState(mainAspect, valid, repeating)
    local state = distantState(aspects.distantFor(mainAspect))
    if repeating then
        local s = pick(valid, {"Opak" .. state, "OpakVystraha"})
        if s then return s end
    end
    return pick(valid, {state, "Vystraha"}, "Vystraha")
end

return aspects
