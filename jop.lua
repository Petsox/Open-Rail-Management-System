-- The operator's screen in the manner of the JOP (jednotné obslužné pracoviště) of ESA 11, after ZTP 5/2000 "JOP IV":
-- the relief of the station in the colours of the JOP, unit menus with the commands, the command queue (zásobník
-- povelů), the communication line with documented commands (A S D F + ENTER), train numbers, the exact time.
-- Everything is drawn through the GUI and Screen libraries of MineOS (grapes); its menu bar and windows are around
-- the relief. What the commands do is in interlocking.lua.
local GUI = require("grapes.GUI")
local screen = require("grapes.Screen")
local keyboard = require("keyboard")
local unicode = require("unicode")
local computer = require("computer")
local route = require("route")

local jop = {}

-- the colours of the JOP
local C = {
    BLACK = 0x000000, GREY = 0xB2B2B2, DIM = 0x787878, DARK = 0x3C3C3C, WHITE = 0xFFFFFF, RED = 0xFF0000,
    GREEN = 0x00FF00, YELLOW = 0xFFFF00, CYAN = 0x00FFFF, BLUE = 0x0000FF, BROWN = 0x800000,
    DARK_CYAN = 0x008080, MAGENTA = 0x990099,
}
jop.colors = C

local CHOICE_STEP, HIGHLIGHT, DOCUMENT_TIME, SEQUENCE_TIME = 15, 5, 180, 15
local MENU_WIDTH, MENU_WIDTH_SHORT = 32, 7

---------------------------------------------------------------------------------------------------
-- symbols

-- The bends are diagonal strokes, one cell each. They lie above the basic plane of Unicode, older versions of
-- OpenComputers take them for two characters: the bends are angular there.
local slanted = unicode.len("🮠") == 1
local TRACK = {
    ["═"] = "━", ["║"] = "┃",
    ["╔"] = slanted and "🮣" or "┏", ["╗"] = slanted and "🮢" or "┓",
    ["╚"] = slanted and "🮡" or "┗", ["╝"] = slanted and "🮠" or "┛",
    ["╞"] = "┣", ["╡"] = "┫", ["╥"] = "┳", ["╨"] = "┻",
    ["╠"] = "┣", ["╣"] = "┫", ["╦"] = "┳", ["╩"] = "┻",
    ["⦗"] = "⦗", ["⦘"] = "⦘", ["︹"] = "┃", ["︺"] = "┃",
}
local TUNNEL = {["⦗"] = true, ["⦘"] = true, ["︹"] = true, ["︺"] = true}
local DASHED = {["━"] = "╍", ["┃"] = "╏"}
-- a switch without supervision shows both its directions
local BOTH = {LRD = "┳", LRU = "┻", UDR = "┣", UDL = "┫", LDR = "┳", RUL = "┻"}
local SIGNAL = {
    main = {L = "◀", R = "▶", U = "▲", D = "▼"},
    auto = {L = "⮜", R = "⮞", U = "▲", D = "▼"},
    expect = {L = "◁", R = "▷", U = "△", D = "▽"},
    shunting = {L = "❮", R = "❯", U = "˄", D = "˅"},
}

local function bothDirections(cell)
    local a, b = route.GLYPH_DIRS[cell.iconDefault] or {}, route.GLYPH_DIRS[cell.iconToggled] or {}
    local function has(d) return a[d] or b[d] end
    if has("L") and has("R") then return has("D") and BOTH.LRD or BOTH.LRU end
    return has("R") and BOTH.UDR or BOTH.UDL
end

---------------------------------------------------------------------------------------------------

local View = {}
View.__index = View

local function ulen(s) return unicode.len(s) end

local function fit(s, width)
    if ulen(s) > width then return unicode.sub(s, 1, math.max(0, width - 1)) .. "…" end
    return s
end

-- options: ilk (interlocking), config, name of the station, settings (table, changed here), clock() -> text,
-- detector = {state() -> "ok" / "lost" / nil, windowLines() -> list, load(), scan()}, states(name) -> list of the states
-- of a signal, onQuit(), onSettings()
function jop.new(options)
    local self = setmetatable({}, View)
    self.ilk, self.config, self.options = options.ilk, options.config, options
    self.settings = options.settings
    self.graph, self.layout = self.ilk.graph, self.ilk.layout
    self.journal = {}
    self.faults = 0
    self.comm = {mode = "idle"}
    self.phase = false

    self.workspace = GUI.workspace()
    self.width, self.height = self.workspace.width, self.workspace.height
    self:prepare()

    self.relief = self.workspace:addChild(GUI.object(1, 1, self.width, self.height))
    self.relief.draw = function() self:drawRelief() end
    self.relief.eventHandler = function(_, _, e1, _, x, y, button)
        if e1 == "touch" then self:touch(math.ceil(x), math.ceil(y), button) end
    end
    self:makeTopRow()
    self.line = self.workspace:addChild(GUI.object(1, self.height, self.width, 1))
    self.line.draw = function() self:drawLine() end
    self.line.eventHandler = function(_, _, e1, _, x, _, button)
        if e1 == "touch" then self:touchLine(math.ceil(x), button) end
    end
    return self
end

---------------------------------------------------------------------------------------------------
-- the relief: what stands where

function View:prepare()
    local ilk, config = self.ilk, self.config
    self.cells, self.hit, self.texts = {}, {}, {}
    local function hit(x, y, unit, weak)
        local k = route.key(x, y)
        if not weak or not self.hit[k] then self.hit[k] = unit end
    end

    for k, cell in pairs(self.graph.cells) do
        if cell.kind == "track" and not self.graph.signalAt[k] then
            local section = self.layout.cellSection[k]
            self.cells[#self.cells + 1] = {x = cell.x, y = cell.y, glyph = TRACK[cell.glyph] or cell.glyph, tunnel = TUNNEL[cell.glyph], section = section}
            if section then hit(cell.x, cell.y, {type = "K", name = section, x = cell.x, y = cell.y}) end
        end
    end
    for _, name in ipairs(ilk.crossingOrder) do
        for _, c in ipairs(ilk.crossings[name].cells) do
            local cell = route.cellAt(self.graph, c.x, c.y)
            c.track = cell and TRACK[cell.glyph] or "━"
            c.road = c.track == "┃" and "╫" or "╪"
            c.section = self.layout.cellSection[route.key(c.x, c.y)]
            hit(c.x, c.y, {type = "P", name = name, x = c.x, y = c.y})
        end
    end

    -- The texts: labels stand where the layout has them; the names of signals and switches look for a free place around
    -- their symbol, the usual one first (above a signal to the left, below one to the right).
    local taken = {}
    local function addText(x, y, text, kind, unit)
        self.texts[#self.texts + 1] = {x = x, y = y, text = text, kind = kind}
        for i = 0, ulen(text) - 1 do
            taken[route.key(x + i, y)] = unicode.sub(text, i + 1, i + 1)
            if unit then hit(x + i, y, unit, true) end
        end
    end
    -- two texts side by side can be told apart only when a number meets a letter ("19Se8", not "2523")
    local function mingles(a, b)
        return a ~= nil and (a:match("%d") ~= nil) == (b:match("%d") ~= nil)
    end
    local function isFree(x, y, text, gap)
        local n = ulen(text)
        if y < 2 or y >= self.height or x < 1 or x + n - 1 > self.width then return false end
        for i = 0, n - 1 do
            local k = route.key(x + i, y)
            if taken[k] or self.graph.cells[k] then return false end
        end
        local before, after = taken[route.key(x - 1, y)], taken[route.key(x + n, y)]
        if gap then return not before and not after end
        return not mingles(before, unicode.sub(text, 1, 1)) and not mingles(after, unicode.sub(text, n, n))
    end
    local function place(places, text, kind, unit)
        for pass = 1, 2 do
            for _, p in ipairs(places) do
                if isFree(p[1], p[2], text, pass == 1) then return addText(p[1], p[2], text, kind, unit) end
            end
        end
        -- (no room at all: the symbol has no name, its menu says it)
    end
    -- places in a row above or below (x = where the middle of the text is), moved aside by turns
    local function around(x, rows, n)
        local places = {}
        for _, y in ipairs(rows) do
            for _, move in ipairs({0, 1, -1, 2, -2}) do places[#places + 1] = {x - math.floor((n - 1) / 2) + move, y} end
        end
        return places
    end

    for _, l in pairs(config.Labels or {}) do
        local text = tostring(l[3])
        addText(l[1] - math.floor((ulen(text) - 1) / 2), l[2], text, text:lower():match("^nást") and "platform" or "label")
    end
    for pass = 1, 2 do    -- the signals trains obey have the first choice
        for _, name in ipairs(ilk.signalOrder) do
            local s = ilk.signals[name]
            if (pass == 1) == route.isTrainSignal(s.kind) then
                local unit = {type = "S", name = name, x = s.x, y = s.y}
                hit(s.x, s.y, unit)
                local label = ilk:shortName(name)
                local n = ulen(label)
                local places
                if s.dir == "L" then places = around(s.x, {s.y - 1, s.y + 1}, n)
                elseif s.dir == "R" then places = around(s.x, {s.y + 1, s.y - 1}, n)
                elseif s.dir == "U" then places = {{s.x + 1, s.y}, {s.x - n, s.y}, {s.x + 2, s.y}}
                else places = {{s.x - n, s.y}, {s.x + 1, s.y}, {s.x - n - 1, s.y}} end
                place(places, label, "signal", unit)
            end
        end
    end
    for _, name in ipairs(ilk.switchOrder) do
        local s = ilk.switches[name]
        local unit = {type = "V", name = name, x = s.x, y = s.y}
        hit(s.x, s.y, unit)
        local a, b = s.iconDefault, s.iconToggled
        local below = a == "╝" or b == "╝" or a == "╚" or b == "╚"    -- the diverging track leads up
        local label = ilk:switchName(name)
        s.both = bothDirections(s)
        place(around(s.x, below and {s.y + 1, s.y - 1} or {s.y - 1, s.y + 1}, ulen(label)), label, "switch", unit)
    end

    -- where the number of a train is shown: the longest straight run of cells of the section
    self.numberPlace = {}
    for id, section in pairs(self.layout.byId) do
        local best, run
        table.sort(section.cells, function(a, b)
            if a.y ~= b.y then return a.y < b.y end
            return a.x < b.x
        end)
        for _, c in ipairs(section.cells) do
            local cell = route.cellAt(self.graph, c.x, c.y)
            if cell and cell.kind == "track" and TRACK[cell.glyph] == "━" and not self.graph.signalAt[route.key(c.x, c.y)] then
                if run and run.y == c.y and run.x + run.n == c.x then run.n = run.n + 1
                else run = {x = c.x, y = c.y, n = 1} end
                if not best or run.n > best.n then best = run end
            end
        end
        self.numberPlace[id] = best or (section.cells[1] and {x = section.cells[1].x, y = section.cells[1].y, n = 1})
    end
end

---------------------------------------------------------------------------------------------------
-- the relief: how it looks

-- colour of a track section, its background, and whether it flashes
function View:sectionLook(id)
    local ilk = self.ilk
    local back = C.BLACK
    if not id then return C.GREY, back end
    if ilk.tags["K:" .. id] then back = C.DARK_CYAN elseif ilk.closures["K:" .. id] then back = C.BROWN end
    if self.lost then return C.MAGENTA, back end
    if ilk:occ(id) then return C.RED, back, ilk.releaseChoice[id] end
    if ilk.releaseChoice[id] then
        return ilk:lockOf(id) and (ilk:lockOf(id).kind == "PC" and C.WHITE or C.GREEN) or C.GREY, back, true
    end
    if ilk.emergency then
        for _, chosen in ipairs(ilk.emergency.sections) do
            if chosen == id then return C.CYAN, back end
        end
    end
    local r = ilk:lockOf(id)
    if r then return r.kind == "PC" and C.WHITE or C.GREEN, back end
    return C.GREY, back
end

function View:signalLook(s)
    local ilk = self.ilk
    local r = ilk:routeFrom(s.name)
    local shape = s.kind == "shunting" and SIGNAL.shunting or s.kind == "expect" and SIGNAL.expect
        or r and r.auto and SIGNAL.auto or SIGNAL.main
    local glyph = shape[s.dir] or "●"
    local back = ilk.tags["S:" .. s.name] and C.DARK_CYAN or C.BLACK
    if ilk.forced[s.name] then return glyph, C.BLUE, back end
    if ilk.blocked[s.name] then return glyph, C.RED, back end
    if s.refused then return glyph, C.MAGENTA, back end
    if s.kind == "expect" then return glyph, s.aspect == "vystraha" and C.GREY or C.GREEN, back end
    if s.aspect == "pn" then return glyph, C.WHITE, back, true end
    if s.aspect == "posun" then return glyph, C.WHITE, back end
    if s.aspect ~= "stuj" then return glyph, C.GREEN, back end
    return glyph, C.GREY, back
end

function View:switchLook(s)
    local ilk = self.ilk
    local back = ilk.tags["V:" .. s.name] and C.DARK_CYAN or ilk.closures["V:" .. s.name] and C.BROWN or C.BLACK
    if s.lost then return s.both, C.BLACK, C.RED, true end
    if s.target ~= nil then return s.both, C.BLACK, C.GREY end
    local glyph = TRACK[ilk:switchIcon(s.name)] or "?"
    if self.lost then return glyph, C.MAGENTA, back end
    if ilk:switchOccupied(s.name) then return glyph, C.RED, back end
    local r = ilk:switchHeld(s.name)
    if r and r.status == "zaver" then
        if r.flank[s.name] then return glyph, C.GREY, back end
        return glyph, r.kind == "PC" and C.WHITE or C.GREEN, back
    end
    if s.locked then return glyph, C.CYAN, back end
    return glyph, C.GREY, back
end

function View:crossingLook(c, place)
    local ilk = self.ilk
    local back = ilk.tags["P:" .. c.name] and C.DARK_CYAN or C.BLACK
    if c.fault then return place.road, C.RED, back, true end
    if c.emergencyOpen then return place.road, C.RED, back end
    local color, sectionBack = self:sectionLook(place.section)
    if back == C.BLACK then back = sectionBack end
    if c.closed and c.down then return place.track, color, back end
    if c.closed then return place.road, C.GREY, back, true end    -- the warning runs, the barriers go down
    return place.road, C.GREY, back
end

local CHOICE_BACK = {VC = {C.GREEN, C.BLACK}, PC = {C.WHITE, C.BLACK}}

-- The picture as a list of cells {x, y, symbol, colour, background}; returns true when it is not the last one.
function View:refresh()
    local ilk = self.ilk
    local picture, signature, flashing = {}, {}, false
    local dark = self.phase
    local function put(x, y, glyph, fore, back, flash)
        if flash then
            flashing = true
            if dark then
                if back == C.BLACK then fore = C.DARK else fore, back = back, C.BLACK end
            end
        end
        picture[#picture + 1] = {x, y, glyph, fore, back}
    end
    local detected = next(ilk.occupied) ~= nil
    local looks = {}
    for id in pairs(self.layout.byId) do
        local fore, back, flash = self:sectionLook(id)
        looks[id] = {fore, back, flash, detected and ilk:occ(id) == nil}
    end
    for _, c in ipairs(self.cells) do
        local look = looks[c.section]
        if look then
            put(c.x, c.y, look[4] and DASHED[c.glyph] or c.glyph, c.tunnel and look[1] == C.GREY and C.BLUE or look[1], look[2], look[3])
        else
            put(c.x, c.y, c.glyph, c.tunnel and C.BLUE or C.GREY, C.BLACK)
        end
    end
    for _, name in ipairs(ilk.crossingOrder) do
        local c = ilk.crossings[name]
        for _, place in ipairs(c.cells) do put(place.x, place.y, self:crossingLook(c, place)) end
    end
    for _, name in ipairs(ilk.switchOrder) do
        local s = ilk.switches[name]
        put(s.x, s.y, self:switchLook(s))
    end
    for _, name in ipairs(ilk.signalOrder) do
        local s = ilk.signals[name]
        put(s.x, s.y, self:signalLook(s))
    end

    -- the units of a route being chosen
    local marks = {}
    local function mark(kind, x, y) marks[#marks + 1] = {x, y, kind} end
    if self.choice then
        local s = ilk.signals[self.choice.from]
        mark(self.choice.kind, s.x, s.y)
        for _, p in ipairs(self.choice.via) do mark(self.choice.kind, p.x, p.y) end
    end
    if self.chosen then
        for _, p in ipairs(self.chosen.points) do mark(self.chosen.kind, p.x, p.y) end
    end
    if self.menu and self.menu.unit then mark("MENU", self.menu.unit.x, self.menu.unit.y) end
    local at = {}
    for i, p in ipairs(picture) do at[route.key(p[1], p[2])] = i end
    for _, m in ipairs(marks) do
        local p = picture[at[route.key(m[1], m[2])] or 0]
        if p then
            local colors = CHOICE_BACK[m[3]]
            if colors then p[5], p[4] = colors[1], colors[2] else p[5] = C.DARK end
        end
    end
    for i, p in ipairs(picture) do signature[i] = p[3] .. p[4] .. "/" .. p[5] end
    -- numbers of the trains
    self.numberTexts = {}
    for id, number in pairs(ilk.numbers) do
        local place, look = self.numberPlace[id], looks[id]
        if place and look then
            local n = ulen(number)
            local inside = n <= place.n
            local x = place.x + math.floor((place.n - n) / 2)
            self.numberTexts[#self.numberTexts + 1] = {x, inside and place.y or place.y - 1, number, look[1]}
            signature[#signature + 1] = id .. "=" .. number .. look[1]
        end
    end
    table.sort(signature)
    local text = table.concat(signature)
    self.flashing = flashing
    if text == self.signature then return false end
    self.signature, self.picture = text, picture
    return true
end

function View:drawRelief()
    screen.drawRectangle(1, 1, self.width, self.height, C.BLACK, C.GREY, " ")
    if not self.picture then self:refresh() end
    for _, p in ipairs(self.picture) do screen.set(p[1], p[2], p[5], p[4], p[3]) end
    local colors = {switch = self.settings.switchNames and C.DIM, signal = self.settings.signalNames and C.DIM, label = C.GREY, platform = C.WHITE}
    for _, t in ipairs(self.texts) do
        if colors[t.kind] then
            screen.drawRectangle(t.x, t.y, ulen(t.text), 1, t.kind == "platform" and C.BLUE or C.BLACK, C.GREY, " ")
            screen.drawText(t.x, t.y, colors[t.kind], t.text)
        end
    end
    if self.settings.trainNumbers then
        for _, t in ipairs(self.numberTexts) do
            screen.drawRectangle(t[1], t[2], ulen(t[3]), 1, C.BLACK, t[4], " ")
            screen.drawText(t[1], t[2], t[4], t[3])
        end
    end
end

---------------------------------------------------------------------------------------------------
-- the top row: the menu bar of MineOS, the command queue, the clock

function View:makeTopRow()
    local width = 44
    self.bar = self.workspace:addChild(GUI.menu(1, 1, width, 0x2D2D2D, 0xE1E1E1, 0x3366CC, 0xFFFFFF))

    local main = self.bar:addContextMenuItem("ORMS")
    main:addItem("O programu").onTouch = function() self:about() end
    main:addSeparator()
    main:addItem("Ukončit").onTouch = function()
        self:document("KONEC", {"všechna návěstidla se přestaví na Stůj a přejezdy se otevřou"}, function() self.options.onQuit() end)
    end

    local station = self.bar:addContextMenuItem("Stanice")
    station:addItem("Všechna návěstidla Stůj").onTouch = function() self:stopAll() end
    station:addItem("Výhybky do základní polohy").onTouch = function() self:switchesHome() end
    station:addItem("Nouzové rušení závěrů (NUZ)").onTouch = function() self:runEmergencyRelease() end
    station:addSeparator()
    station:addItem("Nahrát stanici do detektoru").onTouch = function() self:report(self.options.detector.load()) end
    station:addItem("Najít kolejové obvody").onTouch = function() self:report(self.options.detector.scan()) end

    local show = self.bar:addContextMenuItem("Zobrazení")
    local items = {
        {"switchNames", "Čísla výhybek"}, {"signalNames", "Názvy návěstidel"}, {"trainNumbers", "Čísla vlaků"},
        {"menuTexts", "Popisy v menu jednotek"}, {"sequence", "Potvrzování A S D F"}, {"sound", "Zvuk při poruše"},
    }
    for _, i in ipairs(items) do
        local key, text = i[1], i[2]
        local item = show:addItem(text)
        item.onTouch = function()
            self.settings[key] = not self.settings[key]
            self:labelSettings()
            self.options.onSettings()
        end
        i.item = item
    end
    self.settingItems, self.settingMenu = items, show
    self:labelSettings()

    local windows = self.bar:addContextMenuItem("Okna")
    windows:addItem("Deník").onTouch = function() self:journalWindow() end
    windows:addItem("Kolejové úseky").onTouch = function() self:sectionsWindow() end
    windows:addItem("Jízdní cesty").onTouch = function() self:routesWindow() end

    local help = self.bar:addContextMenuItem("Nápověda")
    help:addItem("Ovládání").onTouch = function() self:helpWindow() end
    help:addItem("Barvy a symboly").onTouch = function() self:colorsWindow() end

    self.stackX = width + 1
    self.clockWidth = 21
    self.stack = self.workspace:addChild(GUI.object(self.stackX, 1, self.width - width, 1))
    self.stack.draw = function() self:drawStack() end
    self.stack.eventHandler = function(_, _, e1, _, x, _, button)
        if e1 == "touch" then self:touchStack(math.ceil(x), button) end
    end
end

function View:labelSettings()
    for _, i in ipairs(self.settingItems) do i.item.text = (self.settings[i[1]] and "● " or "  ") .. i[2] end
    self.settingMenu:update()
end

function View:drawStack()
    local ilk, x = self.ilk, self.stackX
    local right = self.width - self.clockWidth
    screen.drawRectangle(x, 1, self.width - x + 1, 1, C.BLACK, C.GREY, " ")
    screen.drawText(right + 2, 1, C.WHITE, self.options.clock())
    screen.drawText(x + 1, 1, ilk.mode == "VZ" and C.WHITE or C.DIM, "VZ")
    screen.drawText(x + 5, 1, ilk.mode == "PV" and C.WHITE or C.DIM, "PV")
    screen.drawText(x + 9, 1, ilk.editing and C.WHITE or C.DIM, "EZ")
    self.whyX = nil
    local r = ilk.queue[1]
    if r then
        local cx = x + 14
        local count = string.format("%02d", #ilk.queue)
        local room = right - cx - 4
        if r.why and ilk:current() == r then
            local why = fit(r.why, room - 16)
            self.whyX, self.whyWidth = cx, ulen(why)
            screen.drawText(cx, 1, r.act and C.YELLOW or C.GREY, why)
            cx = cx + ulen(why) + 2
        end
        screen.drawText(cx, 1, r.why and C.WHITE or C.GREY, fit(ilk:routeName(r), right - cx - 4))
        screen.drawText(right - 2, 1, C.GREY, count)
    end
end

function View:touchStack(x, button)
    local ilk = self.ilk
    if self:busy() then return self:cancel() end
    local place = x - self.stackX
    if button == 1 then return self:cancel() end
    if place >= 1 and place <= 2 then ilk.mode = "VZ"
    elseif place >= 5 and place <= 6 then ilk.mode = "PV"
    elseif place >= 9 and place <= 10 then self:editQueue()
    elseif self.whyX and x >= self.whyX and x < self.whyX + self.whyWidth then
        if ilk:acknowledge() then ilk:step() end
    end
    self:draw()
end

-- EZ: the queue unrolled in the place of the unit menus; it stands still meanwhile
function View:editQueue()
    local ilk = self.ilk
    if ilk.editing then return self:closeMenu() end
    ilk.editing = true
    local function build()
        local items = {}
        for _, r in ipairs(ilk.queue) do
            items[#items + 1] = {abbr = ilk:routeName(r), stay = true, action = function()
                self.marked = self.marked ~= r and r or nil
            end, marked = function() return self.marked == r end}
        end
        if #items == 0 then items[1] = {abbr = "prázdný", stay = true, action = function() end} end
        items[#items + 1] = {abbr = "DELETE", text = "vymazat označený", red = true, stay = true, action = function() self:deleteMarked() end}
        return items
    end
    self:openMenu("ZÁSOBNÍK", build(), nil, function() ilk.editing, self.marked = false, nil end)
    self.menu.build = build
end

function View:deleteMarked()
    if not self.marked then return end
    self.ilk:log("obsluha", "vymazáno ze zásobníku " .. self.ilk:routeName(self.marked))
    self.ilk:dropFromQueue(self.marked)
    self.marked = nil
end

---------------------------------------------------------------------------------------------------
-- unit menu: a fixed place in the upper right corner, one column, grey, documented commands red

-- items = {{abbr = "RC", text = "zrušit cestu", action = function, red = bool, stay = bool}, ...}
function View:openMenu(title, items, unit, onClose)
    self:closeMenu()
    if #items == 0 then return end
    local width = self.settings.menuTexts and MENU_WIDTH or MENU_WIDTH_SHORT
    for _, item in ipairs(items) do width = math.max(width, ulen(item.abbr) + 2) end
    width = math.max(width, ulen(title) + 2)
    local menu = self.workspace:addChild(GUI.object(self.width - width, 2, width, #items + 1))
    menu.unit, menu.items, menu.title, menu.selected, menu.onClose = unit, items, title, nil, onClose
    menu.draw = function() self:drawMenu(menu) end
    menu.eventHandler = function(_, _, e1, _, _, y, button)
        if e1 ~= "touch" then return end
        if button == 1 then return self:cancel() end
        local i = math.ceil(y) - menu.y
        if menu.items[i] then self:runMenu(menu, i) end
    end
    self.menu = menu
    self:draw()
end

function View:drawMenu(menu)
    screen.drawRectangle(menu.x, menu.y, menu.width, 1, C.DARK, C.WHITE, " ")
    screen.drawText(menu.x + 1, menu.y, C.WHITE, menu.title)
    screen.drawRectangle(menu.x, menu.y + 1, menu.width, #menu.items, C.GREY, C.BLACK, " ")
    for i, item in ipairs(menu.items) do
        local y = menu.y + i
        local color = item.red and C.RED or C.BLACK
        if menu.selected == i or (item.marked and item.marked()) then
            screen.drawRectangle(menu.x, y, menu.width, 1, C.BROWN, C.WHITE, " ")
            color = C.WHITE
        end
        screen.drawText(menu.x + 1, y, color, item.abbr)
        if self.settings.menuTexts and item.text then
            screen.drawText(menu.x + 8, y, menu.selected == i and C.WHITE or item.red and C.RED or C.DARK, fit(item.text, menu.width - 9))
        end
    end
    GUI.drawShadow(menu.x, menu.y, menu.width, #menu.items + 1, 0.5, true)
end

function View:runMenu(menu, i)
    local item = menu.items[i]
    menu.selected = i
    if item.stay then
        item.action()
        if menu.build and self.menu == menu then
            menu.items = menu.build()
            menu.height, menu.selected = #menu.items + 1, nil
        end
    else
        self:closeMenu()
        item.action()
        self.ilk:step()
    end
    self:draw()
end

function View:closeMenu()
    local menu = self.menu
    if not menu then return false end
    self.menu = nil
    menu:remove()
    if menu.onClose then menu.onClose() end
    self:draw()
    return true
end

---------------------------------------------------------------------------------------------------
-- the communication line

function View:say(text)
    self.comm = {mode = "text", text = text, till = computer.uptime() + 20}
end

-- a wrong operation: steady red on white until any mouse button
function View:refuse(text)
    if text then self.comm = {mode = "refused", text = text} end
end

-- the result of a command of the interlocking: nil = done
function View:result(why)
    if why then self:refuse(why) end
    return why == nil
end

function View:report(ok, text)
    if ok then self:say(text) else self:refuse(text) end
    self:draw()
end

-- a fault: flashing red on white until ENTER or a click
function View:fault(text)
    self.faults = self.faults + 1
    if self.settings.sound then computer.beep(880, 0.15) end
    if self.comm.mode == "idle" or self.comm.mode == "text" then self.comm = {mode = "fault", text = text} end
end

-- a text to be typed: done(text) with ENTER
function View:ask(prompt, value, limit, digits, done)
    self.comm = {mode = "input", text = prompt, value = value or "", limit = limit, digits = digits, done = done, till = computer.uptime() + DOCUMENT_TIME}
end

-- a documented command: the unfulfilled conditions are listed, the operator confirms by A S D F and ENTER
function View:document(text, conditions, action)
    self.comm = {mode = "document", text = text, conditions = conditions or {}, typed = "", action = action, till = computer.uptime() + DOCUMENT_TIME}
    self.ilk:log("obsluha", "volba " .. text)
    if #self.comm.conditions > 0 then
        local lines = self.comm.conditions
        local width = 30
        for _, l in ipairs(lines) do width = math.max(width, ulen(l) + 4) end
        width = math.min(width, self.width - 2)
        local window = self.workspace:addChild(GUI.object(1, self.height - #lines - 1, width, #lines + 1))
        window.draw = function()
            screen.drawRectangle(window.x, window.y, width, #lines + 1, C.WHITE, C.BLACK, " ")
            screen.drawText(window.x + 1, window.y, C.RED, "NESPLNĚNÉ PODMÍNKY")
            for i, l in ipairs(lines) do screen.drawText(window.x + 2, window.y + i, C.BLACK, fit(l, width - 3)) end
        end
        self.comm.window = window
    end
end

function View:endCommand()
    if self.comm.window then self.comm.window:remove() end
    self.comm = {mode = "idle"}
end

function View:confirmDocument()
    local comm = self.comm
    if self.settings.sequence and comm.typed ~= "ASDF" then return end
    self:endCommand()
    self.ilk:log("obsluha", "potvrzeno " .. comm.text)
    if self:result(comm.action()) and self.comm.mode == "idle" then self:say(comm.text .. " provedeno") end
    self.ilk:step()
end

function View:busy() return self.comm.mode == "document" or self.comm.mode == "input" end

function View:drawLine()
    local comm, y = self.comm, self.height
    local fore, back, text = C.WHITE, C.BLACK, nil
    screen.drawRectangle(1, y, self.width, 1, C.BLACK, C.GREY, " ")
    if comm.mode == "refused" then
        text, fore, back = comm.text, C.RED, C.WHITE
    elseif comm.mode == "fault" then
        text, fore, back = comm.text, self.phase and C.WHITE or C.RED, self.phase and C.RED or C.WHITE
    elseif comm.mode == "document" then
        text, fore, back = comm.text .. (self.settings.sequence and "   potvrďte A S D F + ENTER: " or "   potvrďte ENTER "), C.RED, C.WHITE
    elseif comm.mode == "text" then
        text = comm.text
    elseif comm.mode == "input" then
        text = comm.text .. " "
    elseif self.choice then
        text = self.choice.kind .. " " .. self.ilk:shortName(self.choice.from) .. string.rep(" V", #self.choice.via) .. "  – konec cesty: levým na kolej nebo návěstidlo, Shift = variantní bod"
    else
        -- the calling-on signals about to go out
        local parts = {}
        for name, till in pairs(self.ilk.pn) do
            local left = math.ceil(till - self.ilk.time)
            if left < self.ilk.PN_WARNING then parts[#parts + 1] = string.format("PN %s :%02d", self.ilk:shortName(name), math.max(left, 0)) end
        end
        table.sort(parts)
        if #parts > 0 then
            text, fore, back = table.concat(parts, "  "), C.RED, C.WHITE
        else
            local r = self:releasing()
            if r then text = r end
        end
    end
    local x = 2
    if text then
        text = fit(text, self.width - 40)
        if back ~= C.BLACK then screen.drawRectangle(1, y, ulen(text) + 2, 1, back, fore, " ") end
        screen.drawText(x, y, fore, text)
        x = x + ulen(text)
    end
    if comm.mode == "input" or (comm.mode == "document" and self.settings.sequence) then
        local value = comm.value or comm.typed
        screen.drawRectangle(x, y, math.max(comm.limit or 4, 4) + 2, 1, C.WHITE, C.BLACK, " ")
        screen.drawText(x, y, C.BLACK, value)
        screen.set(x + ulen(value), y, C.BROWN, C.WHITE, " ")
    end

    -- on the right: the detector and the faults nobody looked at yet
    local state = self.options.detector.state()
    local detector = state == "ok" and "KOLEJOVÉ OBVODY" or state == "lost" and "KOLEJOVÉ OBVODY: ZTRÁTA KOMUNIKACE" or "BEZ KOLEJOVÝCH OBVODŮ"
    screen.drawText(self.width - ulen(detector), y, state == "ok" and C.DIM or state == "lost" and C.MAGENTA or C.DARK, detector)
    self.faultX = nil
    if self.faults > 0 then
        local label = " PORUCHY " .. self.faults .. " "
        self.faultX = self.width - ulen(detector) - ulen(label) - 2
        screen.drawRectangle(self.faultX, y, ulen(label), 1, C.RED, C.WHITE, " ")
        screen.drawText(self.faultX, y, C.WHITE, label)
    end
end

-- "RC VC L-1K :143"
function View:releasing()
    local parts = {}
    for _, r in ipairs(self.ilk.routes) do
        local left = self.ilk:timeLeft(r)
        if left then parts[#parts + 1] = "RC " .. self.ilk:routeName(r) .. string.format(" :%d", math.ceil(left)) end
    end
    if self.ilk.emergency then parts[#parts + 1] = string.format("NUZ :%d", math.ceil(self.ilk.emergency.till - self.ilk.time)) end
    return #parts > 0 and table.concat(parts, "  ") or nil
end

function View:touchLine(x, button)
    if self.faultX and x >= self.faultX and x < self.faultX + 14 then
        self:journalWindow()
    elseif button == 1 then
        return self:cancel()
    elseif self.comm.mode == "document" and not self.settings.sequence then
        self:confirmDocument()
    elseif self.comm.mode ~= "document" and self.comm.mode ~= "input" then
        self:endCommand()
    end
    self:draw()
end

---------------------------------------------------------------------------------------------------
-- choosing: left button, Shift + left button, right button

-- cancels the last step of what is going on; false when there was nothing
function View:cancel()
    local done = true
    if self.comm.mode ~= "idle" and self.comm.mode ~= "text" then
        self:endCommand()
    elseif self.menu then
        self:closeMenu()
    elseif self.choice then
        if #self.choice.via > 0 then table.remove(self.choice.via) else self.choice = nil end
    elseif self.chosen and self.ilk:dropFromQueue(self.chosen.route) then
        self:say(self.ilk:routeName(self.chosen.route) .. " zrušena")
        self.chosen = nil
    else
        done = false
    end
    self:draw()
    return done
end

function View:start(kind, name)
    if not self.ilk:canStart(kind, name) then
        return self:refuse("od návěstidla " .. self.ilk:shortName(name) .. (kind == "PC" and " nelze posunovat" or " nevede vlaková cesta"))
    end
    self.chosen = nil
    self.choice = {kind = kind, from = name, via = {}, till = computer.uptime() + CHOICE_STEP}
end

-- The end of the route. A signal chosen at the wrong end of its track (it does not lead there) is replaced by the one
-- at the other end, for which the train really stands.
function View:finish(target, x, y)
    local choice, ilk = self.choice, self.ilk
    self.choice = nil
    local r, why = ilk:choose(choice.kind, choice.from, target, choice.via)
    if not r and #choice.via == 0 and not ilk:findWay(choice.kind, choice.from, target) then
        local s = ilk.signals[choice.from]
        local other = route.nextSignal(self.graph, s.x, s.y, route.OPPOSITE[s.dir], ilk:accepts(choice.kind))
        if other and other ~= choice.from and other ~= target.signal and ilk:findWay(choice.kind, other, target) then
            choice.from = other
            r, why = ilk:choose(choice.kind, other, target)
        end
    end
    if not r then return self:refuse(why) end
    r.via = #choice.via > 0 and choice.via or nil
    local s = ilk.signals[choice.from]
    local points = {{x = s.x, y = s.y}, {x = x, y = y}}
    for _, p in ipairs(choice.via) do points[#points + 1] = p end
    self.chosen = {kind = choice.kind, route = r, points = points, till = computer.uptime() + HIGHLIGHT}
    self:say(ilk:routeName(r))
    ilk:step()
end

function View:touch(x, y, button)
    local unit = self.hit[route.key(x, y)]
    if self.comm.mode == "refused" or self.comm.mode == "fault" then
        self:endCommand()
        if button == 1 then return self:draw() end
    end
    -- nothing else can be chosen during a documented command
    if button == 1 then
        if not self:cancel() then
            if unit then self:unitMenu(unit) else self:stationMenu() end
        end
        return self:draw()
    end
    if self:busy() then return end
    if self.menu then self:closeMenu() end
    if not unit then return self:draw() end
    local shift = keyboard.isShiftDown() or keyboard.isControlDown()
    if self.choice then
        self.choice.till = computer.uptime() + CHOICE_STEP
        if unit.type == "S" and unit.name == self.choice.from then
            self.choice = nil
        elseif shift then
            table.insert(self.choice.via, {x = unit.x, y = unit.y})
        elseif unit.type == "S" and self.ilk.signals[unit.name].kind ~= "expect" and (self.choice.kind == "PC" or self.ilk.signals[unit.name].kind ~= "shunting") then
            self:finish({signal = unit.name}, unit.x, unit.y)
        else
            self:finish({x = unit.x, y = unit.y}, unit.x, unit.y)
        end
    elseif unit.type == "S" then
        local kind = self.ilk.signals[unit.name].kind
        if kind == "expect" then self:refuse("předvěst se řídí svým hlavním návěstidlem")
        else self:start((shift or kind == "shunting") and "PC" or "VC", unit.name) end
    else
        self:unitMenu(unit)
    end
    self:draw()
end

---------------------------------------------------------------------------------------------------
-- the commands of the units

-- label (štítek) and closure (výluka) of any unit
local function tagItems(self, items, key, name, closure)
    local ilk = self.ilk
    items[#items + 1] = {abbr = "STIT", text = ilk.tags[key] and "změnit štítek" or "vložit štítek", action = function()
        self:ask("STIT " .. name .. ":", ilk.tags[key], 40, false, function(text)
            ilk.tags[key] = text ~= "" and text or nil
            ilk:log("obsluha", "STIT " .. name .. ": " .. (text ~= "" and text or "odstraněn"))
        end)
    end}
    if not closure then return end
    if ilk.closures[key] then
        items[#items + 1] = {abbr = "VYL<", text = "zrušit výluku", red = true, action = function()
            self:document("VYL< " .. name, {}, function()
                ilk.closures[key] = nil
                ilk:log("obsluha", "VYL< " .. name)
            end)
        end}
    else
        items[#items + 1] = {abbr = "VYL>", text = "zavést výluku", action = function()
            ilk.closures[key] = true
            ilk:log("obsluha", "VYL> " .. name)
        end}
    end
end

local menus = {}

function menus.S(self, unit)
    local ilk, name = self.ilk, unit.name
    local s, r = ilk.signals[name], ilk:routeFrom(name)
    local short = ilk:shortName(name)
    local items = {}
    local function add(abbr, text, action, red) items[#items + 1] = {abbr = abbr, text = text, action = action, red = red} end
    local function command(method, ...)
        local args = {...}
        return function() self:result(ilk[method](ilk, name, table.unpack(args))) end
    end
    if s.kind == "expect" then
        items[1] = {abbr = "INFO", text = "patří k návěstidlu " .. s.main, action = function() self:say("předvěst " .. short .. " se řídí návěstidlem " .. s.main) end}
    else
        local queued = false
        for _, q in ipairs(ilk.queue) do queued = queued or q.from == name end
        if (r and r.aspect) or ilk.pn[name] or ilk.forced[name] then add("STUJ", "návěst Stůj", command("stop")) end
        if r and not r.aspect and not r.timer then add("DN", "dovolující návěst", command("allow")) end
        if r and r.kind == "VC" and not r.timer then
            if r.auto then add("AB<", "zrušit automatický provoz", command("setAuto", false))
            else add("AB>", "automaticky stavět dál", command("setAuto", true)) end
        end
        if (r and not r.timer) or queued then add("RC", "zrušit jízdní cestu", command("cancel")) end
        if ilk.blocked[name] then add("ZAM<", "zrušit zamčení", command("block", false))
        else add("ZAM>", "zamknout návěstidlo", command("block", true)) end
        if s.kind ~= "shunting" then add("VC", "začátek vlakové cesty", function() self:start("VC", name) end) end
        if ilk:canStart("PC", name) then add("PC", "začátek posunové cesty", function() self:start("PC", name) end) end
        tagItems(self, items, "S:" .. name, short)
        if ilk.pn[name] then
            add("PPN", "prodloužit přivolávací návěst", command("prolongCallOn"))
        elseif s.kind ~= "shunting" and (not s.valid or s.valid.pn) then
            add("PN", "přivolávací návěst", function()
                self:document("PN " .. short, ilk:callingOnConditions(name), function() return ilk:callOn(name) end)
            end, true)
        end
    end
    add("SERV", "ruční návěst (údržba)", function() self:statesWindow(name) end, true)
    return short, items
end

function menus.V(self, unit)
    local ilk, name = self.ilk, unit.name
    local s, short = ilk.switches[name], ilk:switchName(unit.name)
    local items = {}
    local minus = s.toggled
    if s.target ~= nil then minus = s.target end
    local function position(toggled, emergency) return function() self:result(ilk:throwSwitch(name, toggled, emergency)) end end
    if minus then items[1] = {abbr = "S+", text = "přestavit do polohy plus", action = position(false)}
    else items[1] = {abbr = "S-", text = "přestavit do polohy minus", action = position(true)} end
    if s.locked then
        items[2] = {abbr = "ZAV<", text = "zrušit uzamčení", red = true, action = function()
            self:document("ZAV< " .. short, {}, function() return ilk:lockSwitch(name, false) end)
        end}
    else
        items[2] = {abbr = "ZAV>", text = "uzamknout v této poloze", action = function() ilk:lockSwitch(name, true) end}
    end
    tagItems(self, items, "V:" .. name, "V" .. short, true)
    items[#items + 1] = {abbr = minus and "NS+" or "NS-", text = "nouzově přestavit", red = true, action = function()
        local conditions = {}
        if ilk:switchOccupied(name) then conditions[1] = "výhybka " .. short .. " je obsazena" end
        self:document((minus and "NS+ " or "NS- ") .. short, conditions, function() return ilk:throwSwitch(name, not minus, true) end)
    end}
    return "V" .. short .. (s.lost and " BEZ KONTROLY" or minus and " −" or " +"), items
end

function menus.K(self, unit)
    local ilk, id = self.ilk, unit.name
    local name = ilk:sectionName(id)
    local items = {}
    items[1] = {abbr = "CV", text = "číslo vlaku", action = function()
        self:ask("CV " .. name .. ":", ilk.numbers[id], 6, true, function(text)
            ilk.numbers[id] = text ~= "" and text or nil
            ilk:log("obsluha", "CV " .. name .. ": " .. (text ~= "" and text or "vymazáno"))
        end)
    end}
    tagItems(self, items, "K:" .. id, name, true)
    if ilk.releaseChoice[id] then
        items[#items + 1] = {abbr = "NUZ<", text = "zrušit výběr úseku", action = function() ilk.releaseChoice[id] = nil end}
        items[#items + 1] = {abbr = "NUZ", text = "nouzově zrušit závěry", red = true, action = function() self:runEmergencyRelease() end}
    elseif ilk:lockOf(id) then
        items[#items + 1] = {abbr = "NUZ>", text = "vybrat k nouzovému zrušení", red = true, action = function()
            ilk.releaseChoice[id] = true
            self:say("vyberte další úseky, potom NUZ v menu úseku nebo stanice")
        end}
    end
    return name .. " (" .. id .. ")", items
end

function menus.P(self, unit)
    local ilk, name = self.ilk, unit.name
    local c = ilk.crossings[name]
    local items = {}
    if c.manual then items[1] = {abbr = "UZ<", text = "zrušit uzavření", action = function() ilk:closeCrossing(name, false) end}
    else items[1] = {abbr = "UZ>", text = "uzavřít přejezd", action = function() ilk:closeCrossing(name, true) end} end
    tagItems(self, items, "P:" .. name, name)
    if c.emergencyOpen then
        items[#items + 1] = {abbr = "NOT<", text = "zrušit nouzové otevření", action = function() ilk:openCrossing(name, false) end}
    else
        items[#items + 1] = {abbr = "NOT>", text = "nouzově otevřít", red = true, action = function()
            self:document("NOT> " .. name, c.wanted and {"přes přejezd je postavena jízdní cesta"} or {}, function() return ilk:openCrossing(name, true) end)
        end}
    end
    return "PŘEJEZD " .. name, items
end

function View:unitMenu(unit)
    local title, items = menus[unit.type](self, unit)
    self:openMenu(title, items, unit)
end

function View:stationMenu()
    self:openMenu(self.options.name, {
        {abbr = "KPV", text = "výpis poloh výhybek", action = function() self:switchesWindow() end},
        {abbr = "DENIK", text = "deník", action = function() self:journalWindow() end},
        {abbr = "STUJ", text = "všechna návěstidla Stůj", action = function() self:stopAll() end},
        {abbr = "NUZ", text = "nouzově zrušit vybrané závěry", red = true, action = function() self:runEmergencyRelease() end},
    })
end

function View:runEmergencyRelease()
    local ilk = self.ilk
    local names = {}
    for id in pairs(ilk.releaseChoice) do names[#names + 1] = ilk:sectionName(id) end
    if #names == 0 then
        self:refuse("nejsou vybrány úseky (NUZ> v menu úseku)")
        return self:draw()
    end
    table.sort(names)
    local conditions = {"úseky " .. table.concat(names, ", ")}
    for id in pairs(ilk.releaseChoice) do
        if ilk:occ(id) then conditions[#conditions + 1] = "úsek " .. ilk:sectionName(id) .. " je obsazen" end
    end
    self:document("NUZ", conditions, function() return ilk:emergencyRelease() end)
    self:draw()
end

function View:stopAll()
    for _, name in ipairs(self.ilk.signalOrder) do
        local s = self.ilk.signals[name]
        if s.kind ~= "expect" and (s.aspect ~= "stuj" or self.ilk.forced[name]) then self.ilk:stop(name) end
    end
    self.ilk:step()
    self:say("všechna návěstidla Stůj")
    self:draw()
end

function View:switchesHome()
    local kept = 0
    for _, name in ipairs(self.ilk.switchOrder) do
        if self.ilk:throwSwitch(name, false) then kept = kept + 1 end
    end
    self:say(kept == 0 and "výhybky se stavějí do základní polohy" or "výhybky v závěru nebo obsazené zůstaly: " .. kept)
    self:draw()
end

---------------------------------------------------------------------------------------------------
-- windows (MineOS)

local function windowColor(kind)
    return kind == "porucha" and 0xCC0000 or 0x2D2D2D
end

-- lines = {{text, colour}, ...} or a function giving them (the window follows it then)
function View:textWindow(id, title, width, height, lines, buttons)
    self.windows = self.windows or {}
    if self.windows[id] then self.windows[id]:remove() end
    local window = self.workspace:addChild(GUI.titledWindow(math.floor((self.width - width) / 2), math.floor((self.height - height) / 2), width, height, title, true))
    self.windows[id] = window
    local box = window:addChild(GUI.object(2, 3, width - 2, height - 3 - (buttons and 2 or 0)))
    box.offset = 0
    box.draw = function()
        local list = type(lines) == "function" and lines() or lines
        box.offset = math.max(0, math.min(box.offset, #list - box.height))
        for i = 1, box.height do
            local l = list[i + box.offset]
            if l then screen.drawText(box.x, box.y + i - 1, l[2] or 0x2D2D2D, fit(l[1], box.width)) end
        end
        if #list > box.height then
            local place = math.floor(box.offset / (#list - box.height) * (box.height - 1) + 0.5)
            screen.drawText(box.x + box.width - 1, box.y + place, 0x3366CC, "█")
        end
    end
    box.eventHandler = function(_, _, e1, _, _, _, direction)
        if e1 == "scroll" then
            box.offset = box.offset - direction * 3
            self:draw()
        end
    end
    if buttons then
        local x = 3
        for _, b in ipairs(buttons) do
            local w = ulen(b[1]) + 4
            window:addChild(GUI.button(x, height - 1, w, 1, 0x3366CC, 0xFFFFFF, 0x2D2D2D, 0xFFFFFF, b[1])).onTouch = b[2]
            x = x + w + 2
        end
    end
    local function close()
        window:remove()
        self.windows[id] = nil
        self:draw()
    end
    window.actionButtons.close.onTouch = close
    window.close = close
    self:draw()
    return window
end

function View:journalWindow()
    self.faults = 0
    self:textWindow("journal", "Deník", 100, 30, function()
        local lines = {}
        for i = #self.journal, 1, -1 do
            local e = self.journal[i]
            lines[#lines + 1] = {e.time .. "  " .. e.kind .. string.rep(" ", 9 - ulen(e.kind)) .. e.text, windowColor(e.kind)}
        end
        return lines
    end)
end

function View:sectionsWindow()
    local ilk = self.ilk
    self:textWindow("sections", "Kolejové úseky", 90, 36, function()
        local lines = self.options.detector.windowLines()
        local free, count = 0, 0
        for _, id in ipairs(self.layout.order) do
            local s = self.layout.byId[id]
            local occ = ilk:occ(id)
            count = count + 1
            local state = occ == nil and "bez obvodu" or occ and "OBSAZEN" or "volný"
            local r = ilk:lockOf(id)
            if occ == false then free = free + 1 end
            lines[#lines + 1] = {string.format("%-8s", id) .. " " .. s.name .. string.rep(" ", math.max(1, 34 - ulen(s.name))) .. state .. string.rep(" ", 12 - ulen(state))
                .. (r and "závěr " .. ilk:routeName(r) or "") .. (ilk.numbers[id] and "  vlak " .. ilk.numbers[id] or ""), occ and 0xCC0000 or occ == nil and 0x878787 or nil}
        end
        return lines
    end, {
        {"Nahrát stanici", function() self:report(self.options.detector.load()) end},
        {"Najít kolejové obvody", function() self:report(self.options.detector.scan()) end},
    })
end

function View:routesWindow()
    local ilk = self.ilk
    self:textWindow("routes", "Jízdní cesty", 80, 24, function()
        local lines = {}
        for _, r in ipairs(ilk.routes) do
            local left = ilk:timeLeft(r)
            lines[#lines + 1] = {ilk:routeName(r) .. string.rep(" ", math.max(1, 24 - ulen(ilk:routeName(r))))
                .. (left and string.format("ruší se, zbývá %d s", math.ceil(left)) or r.passed and "vlak v cestě" or r.aspect and "v závěru, návěstidlo dovoluje jízdu" or "v závěru, návěstidlo na Stůj")
                .. (r.auto and "  AB" or "")}
        end
        for _, r in ipairs(ilk.queue) do
            lines[#lines + 1] = {ilk:routeName(r) .. string.rep(" ", math.max(1, 24 - ulen(ilk:routeName(r)))) .. "v zásobníku" .. (r.why and ": " .. r.why or ""), 0x878787}
        end
        if #lines == 0 then lines[1] = {"Není postavena žádná jízdní cesta.", 0x878787} end
        return lines
    end)
end

function View:switchesWindow()
    local ilk = self.ilk
    self:textWindow("switches", "KPV – kontrola poloh výhybek", 60, 30, function()
        local lines, order = {}, {}
        for i, name in ipairs(ilk.switchOrder) do order[i] = name end
        local function number(name) return tonumber(ilk:switchName(name):match("%d+")) or 0 end
        table.sort(order, function(a, b)
            if number(a) ~= number(b) then return number(a) < number(b) end
            return a < b
        end)
        for _, name in ipairs(order) do
            local s = ilk.switches[name]
            local state = s.lost and "BEZ KONTROLY POLOHY" or s.target ~= nil and "přestavuje se" or s.toggled and "−" or "+"
            local r = ilk:switchHeld(name)
            lines[#lines + 1] = {"V" .. ilk:switchName(name) .. string.rep(" ", math.max(1, 10 - ulen(ilk:switchName(name)))) .. state .. string.rep(" ", math.max(1, 22 - ulen(state)))
                .. (r and "závěr " .. ilk:routeName(r) or s.locked and "ZAV" or ""), s.lost and 0xCC0000 or nil}
        end
        return lines
    end)
end

-- every state the signal can show, set by hand; the interlocking does not touch the signal until it is given back
function View:statesWindow(name)
    local ilk = self.ilk
    local states = self.options.states(name)
    if #states == 0 then
        self:refuse("návěstidlo " .. ilk:shortName(name) .. " není připojeno k ovladači Signals")
        return
    end
    local columns = math.min(7, math.max(2, math.ceil(#states / 16)))
    local rows = math.ceil(#states / columns)
    local width, height = 4 + columns * 20, rows + 6
    local window = self.workspace:addChild(GUI.titledWindow(math.floor((self.width - width) / 2), math.floor((self.height - height) / 2), width, height, "Ruční návěst " .. ilk:shortName(name), true))
    local function close() window:remove() self:draw() end
    window.actionButtons.close.onTouch = close
    local current = (ilk.forced[name] or ilk.signals[name].state or ""):lower()
    for i, state in ipairs(states) do
        local column, row = math.floor((i - 1) / rows), (i - 1) % rows
        local now = state:lower() == current
        window:addChild(GUI.button(3 + column * 20, 3 + row, 18, 1, now and 0x33B640 or 0xD2D2D2, state:lower() == "pn" and 0xCC0000 or 0x2D2D2D, 0x3366CC, 0xFFFFFF, state)).onTouch = function()
            close()
            self:document("SERV " .. ilk:shortName(name) .. " " .. state, {"návěst nehlídá stavědlo"}, function() return ilk:force(name, state) end)
            self:draw()
        end
    end
    window:addChild(GUI.button(3, height - 1, width - 4, 1, 0x3366CC, 0xFFFFFF, 0x2D2D2D, 0xFFFFFF, "Vrátit stavědlu")).onTouch = function()
        close()
        ilk:force(name, nil)
        ilk:step()
        self:draw()
    end
    self:draw()
end

local HELP = {
    "VLAKOVÁ CESTA (VC)",
    "  levým na návěstidlo, potom levým na kolej (nebo návěstidlo), kde má končit",
    "  Shift + levým cestou: variantní bod, přes který má cesta vést",
    "POSUNOVÁ CESTA (PC)",
    "  Shift + levým na hlavní návěstidlo, nebo levým na seřaďovací, potom konec",
    "PRAVÉ TLAČÍTKO",
    "  zruší poslední krok volby; bez volby otevře menu jednotky (návěstidlo, výhybka,",
    "  kolejový úsek, přejezd), mimo kolejiště menu stanice",
    "MENU JEDNOTKY",
    "  RC ruší jízdní cestu: bez vlaku před návěstidlem za 5 s, jinak za 1 min (posun)",
    "  nebo 3 min (vlak). DN znovu rozsvítí návěst, která spadla.",
    "  Červené povely jsou povinně dokumentované: vypíší se podmínky a potvrdí se",
    "  napsáním A S D F a klávesou ENTER.",
    "ZÁSOBNÍK POVELŮ (nahoře)",
    "  VZ cesty se stavějí v pořadí volby, PV jen nově zvolené, EZ úprava zásobníku",
    "  šedá podmínka: čeká se; žlutá: vezměte ji na vědomí kliknutím na ni",
    "KLÁVESY",
    "  ENTER potvrzení, Backspace jako pravé tlačítko, šipky pohyb v menu,",
    "  F9 VZ, F10 PV, F12 zruší aktuální povel, DELETE maže označený povel v EZ",
}

function View:helpWindow()
    local lines = {}
    for i, text in ipairs(HELP) do lines[i] = {text, text:sub(1, 1) ~= " " and 0x3366CC or nil} end
    self:textWindow("help", "Ovládání", 86, #lines + 4, lines)
end

function View:colorsWindow()
    local rows = {
        {C.GREY, "volný úsek bez závěru, návěstidlo na Stůj"}, {C.RED, "obsazený úsek, porucha, zamčené návěstidlo"},
        {C.GREEN, "závěr vlakové cesty, návěstidlo dovoluje jízdu"}, {C.WHITE, "závěr posunové cesty, posun dovolen; bliká: přivolávací návěst"},
        {C.CYAN, "uzamčená výhybka (ZAV), probíhá nouzové rušení závěru"}, {C.BLUE, "ručně nastavená návěst, tunel"},
        {C.MAGENTA, "ztráta komunikace s detektorem nebo návěstidlem"}, {C.BROWN, "pozadí: výluka"}, {C.DARK_CYAN, "pozadí: štítek"},
    }
    local window = self:textWindow("colors", "Barvy a symboly", 88, #rows + 9, {})
    local box = window:addChild(GUI.object(3, 3, 84, #rows + 6))
    box.draw = function()
        for i, r in ipairs(rows) do
            local background = i > 7
            screen.drawRectangle(box.x, box.y + i - 1, 5, 1, background and r[1] or C.BLACK, background and C.GREY or r[1], "━")
            screen.drawText(box.x + 7, box.y + i - 1, 0x2D2D2D, r[2])
        end
        local y = box.y + #rows + 1
        local symbols = {{"▶", "hlavní návěstidlo"}, {"❯", "seřaďovací návěstidlo"}, {"⮞", "automatický provoz (AB)"}, {"╪", "přejezd otevřen, bliká: zavírá se"}, {"╍", "úsek bez kolejového obvodu"}, {"┳", "výhybka se přestavuje"}}
        for i, s in ipairs(symbols) do
            local x = box.x + ((i - 1) % 2) * 42
            screen.drawRectangle(x, y + math.floor((i - 1) / 2), 3, 1, C.BLACK, C.GREY, " ")
            screen.set(x + 1, y + math.floor((i - 1) / 2), i == 6 and C.GREY or C.BLACK, i == 6 and C.BLACK or C.GREY, s[1])
            screen.drawText(x + 5, y + math.floor((i - 1) / 2), 0x2D2D2D, s[2])
        end
    end
    self:draw()
end

function View:about()
    self:textWindow("about", "Open Rail Management System", 64, 12, {
        {"Open Rail Management System", 0x3366CC}, {"By Petsox and tpeterka1"}, {""},
        {"Obsluha podle JOP (ZTP 5/2000) stavědla ESA 11,"}, {"závěry jízdních cest podle RZZ AŽD 71 ze SignalCraftu."}, {""},
        {"Okna a menu: knihovny MineOS (LibGrapes)."},
    })
end

---------------------------------------------------------------------------------------------------
-- keys

function View:key(char, code)
    local keys = keyboard.keys
    local comm = self.comm
    local enter = code == keys.enter or code == keys.numpadenter or char == 13
    if comm.mode == "document" then
        if enter then self:confirmDocument()
        elseif code == keys.back then
            if comm.typed == "" then self:cancel() else comm.typed = "" end
        elseif char and char > 32 then
            -- the sequence has to be written within 15 s
            if comm.typed == "" then comm.till = computer.uptime() + SEQUENCE_TIME end
            local typed = comm.typed .. unicode.char(char):upper()
            comm.typed = ("ASDF"):sub(1, #typed) == typed and typed or ""
        end
    elseif comm.mode == "input" then
        if enter then
            self:endCommand()
            comm.done(comm.value)
        elseif code == keys.back then
            comm.value = unicode.sub(comm.value, 1, ulen(comm.value) > 1 and -2 or 0)
            if ulen(comm.value) == 0 then comm.value = "" end
        elseif code == keys.delete then
            comm.value = ""
        elseif char and char >= 32 and ulen(comm.value) < comm.limit and (not comm.digits or (char >= 48 and char <= 57)) then
            comm.value = comm.value .. unicode.char(char)
        end
    elseif code == keys.back then
        self:cancel()
    elseif comm.mode == "refused" or comm.mode == "fault" then
        if enter then self:endCommand() end
    elseif self.menu and (code == keys.up or code == keys.down) then
        local n = #self.menu.items
        local step = code == keys.up and -1 or 1
        self.menu.selected = ((self.menu.selected or (step > 0 and 0 or 1)) - 1 + step) % n + 1
    elseif self.menu and enter and self.menu.selected then
        self:runMenu(self.menu, self.menu.selected)
    elseif code == keys.delete and self.ilk.editing then
        self:deleteMarked()
        if self.menu and self.menu.build then
            self.menu.items = self.menu.build()
            self.menu.height = #self.menu.items + 1
        end
    elseif code == keys.f9 then
        self.ilk.mode = "VZ"
    elseif code == keys.f10 then
        self.ilk.mode = "PV"
    elseif code == keys.f12 then
        local r = self.ilk.queue[1]
        if r then
            self.ilk:dropFromQueue(r)
            self:say(self.ilk:routeName(r) .. " zrušena")
        end
    elseif enter and self.ilk:acknowledge() then
        self.ilk:step()
    else
        return
    end
    self:draw()
end

---------------------------------------------------------------------------------------------------
-- time

function View:log(time, kind, text)
    self.journal[#self.journal + 1] = {time = time, kind = kind, text = text}
    if #self.journal > 300 then table.remove(self.journal, 1) end
    if kind == "porucha" then self:fault(text) end
    self.dirty = true
end

function View:draw() self.dirty = true end

-- Called several times a second; draws only when something changed. The whole screen when the relief did, otherwise
-- only the clock and the line under the relief.
function View:tick()
    local now = computer.uptime()
    local phase = math.floor(now * 2) % 2 == 1
    if phase ~= self.phase then
        self.phase = phase
        if self.flashing or self.comm.mode == "fault" then self.dirty = true end
    end
    if self.choice and now > self.choice.till then
        self.choice = nil
        self:refuse("volba zrušena, vypršel čas")
        self.dirty = true
    end
    if self.chosen and now > self.chosen.till then self.chosen, self.dirty = nil, true end
    if self.comm.till and now > self.comm.till then
        local late = self.comm.mode ~= "text"
        self:endCommand()
        if late then self:refuse("volba zrušena, vypršel čas") end
        self.dirty = true
    end
    self.lost = self.options.detector.state() == "lost"
    if self:refresh() then self.dirty = true end
    local second = math.floor(now)
    if self.dirty then
        self.dirty = false
        self.second = second
        self:refresh()
        self.workspace:draw()
    elseif second ~= self.second then
        self.second = second
        -- (a menu of the bar or a window may lie over the row, then everything is drawn together)
        if self.windows and next(self.windows) then
            self.workspace:draw()
        elseif #self.workspace.children <= 4 + (self.menu and 1 or 0) then
            local x1, y1, x2, y2 = screen.getDrawLimit()
            screen.setDrawLimit(self.stackX, 1, self.width, 1)
            self:drawStack()
            screen.update()
            screen.setDrawLimit(1, self.height, self.width, self.height)
            self:drawLine()
            screen.update()
            screen.setDrawLimit(x1, y1, x2, y2)
        end
    end
end

return jop
