local utils = {}

-- Function: utils.switchActivateState
-- Description: What boolean to send to setActive so the switch's PHYSICAL position matches
--              which icon it should be showing -- switch[3] (default/untoggled) when
--              toggled is false, switch[4] (toggled) when toggled is true. This is a pure
--              position rule and has nothing to do with which icon happens to look curved:
--              switch[3] is "deactivated" and switch[4] is "activated" purely because
--              they're listed first/second, by convention, for every layout author to rely
--              on consistently.
--              Normally that maps straight onto the controller: activate(false) shows
--              switch[3], activate(true) shows switch[4]. A rare physical switch block ends
--              up wired/placed backwards from every other one, so sending activate(false)
--              actually shows ITS switch[4] instead -- mark those by adding a 6th element,
--              `true`, to that one Config.Switches entry
--              ({x, y, iconDefault, iconToggled, name, true}), which flips the boolean sent
--              for that switch only. Every other switch is unaffected (switch[6] is nil).
--              The same rule turns the activation the detector reports back into the position.
-- Parameters: switch - table containing the switch data
--             toggled - whether the switch should be showing its switch[4] icon
-- Returns: boolean
function utils.switchActivateState(switch, toggled)
    if switch and switch[6] == true then
        return not toggled
    end
    return toggled
end

-- Function: utils.readFile / utils.writeFile
-- Description: A whole text file at once; readFile returns nil when it is not there.
function utils.readFile(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
end

function utils.writeFile(path, text)
    local file = io.open(path, "w")
    if not file then return false end
    file:write(text)
    file:close()
    return true
end

local function lastSunday(year, month)
    -- day of the week of the 31st (both March and October have 31 days), Zeller's congruence; 0 = Sunday
    local m, y = month, year
    if m < 3 then m, y = m + 12, y - 1 end
    local h = (31 + math.floor(13 * (m + 1) / 5) + y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)) % 7
    return 31 - (h + 6) % 7
end

-- Function: utils.czechTime
-- Description: Unix time (UTC) -> "28.12.2026 17:32:05" in Czech time, summer time included. Worked out here,
--              because os.date of OpenOS knows only the time of the game.
function utils.czechTime(unix)
    local function civil(t)
        local days, seconds = math.floor(t / 86400), math.floor(t % 86400)
        local z = days + 719468
        local era = math.floor(z / 146097)
        local doe = z - era * 146097
        local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
        local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
        local mp = math.floor((5 * doy + 2) / 153)
        local month = mp < 10 and mp + 3 or mp - 9
        return yoe + era * 400 + (month <= 2 and 1 or 0), month, doy - math.floor((153 * mp + 2) / 5) + 1, seconds
    end
    local year, month, day, seconds = civil(unix)
    local summer
    if month == 3 then summer = day > lastSunday(year, 3) or (day == lastSunday(year, 3) and seconds >= 3600)
    elseif month == 10 then summer = day < lastSunday(year, 10) or (day == lastSunday(year, 10) and seconds < 3600)
    else summer = month > 3 and month < 10 end
    year, month, day, seconds = civil(unix + (summer and 7200 or 3600))
    return string.format("%02d.%02d.%04d %02d:%02d:%02d", day, month, year, math.floor(seconds / 3600), math.floor(seconds / 60) % 60, seconds % 60)
end

return utils
