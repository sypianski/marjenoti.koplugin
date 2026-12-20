-- Wiring of main.lua on stubbed KOReader modules: a page with far more notes
-- than the margin holds is drawn without overlapping boxes and with a "+N"
-- marker; notes come from the page margin, not from a word scan.
-- Run from the plugin directory:  lua tests/main_test.lua
package.path = "./?.lua;" .. package.path

local fails = 0
local function check(name, cond, extra)
    if not cond then fails = fails + 1; print("FAIL: " .. name .. (extra and (" — " .. tostring(extra)) or "")) end
end

local SW, SH, LH = 600, 800, 20
local Class = {}
function Class:extend(o) o = o or {}; o.__index = o; return setmetatable(o, { __index = self }) end
function Class:new(o) o = self:extend(o); if o.init then o:init() end; return o end

local collect_words_calls = 0
local stubs = {
    ["ffi/blitbuffer"] = { COLOR_WHITE = 0, COLOR_BLACK = 1 },
    ["datastorage"] = { getSettingsDir = function() return "/tmp" end },
    ["device"] = { screen = { getWidth = function() return SW end, getHeight = function() return SH end } },
    ["ui/font"] = { getFace = function(_, name) return { name = name } end, fontmap = {} },
    ["luasettings"] = { open = function() return { readSetting = function() end, saveSetting = function() end, flush = function() end } end },
    ["ui/widget/textboxwidget"] = { new = function(_, o)
        local lines = math.ceil(#o.text / 20)
        return { getSize = function() return { h = lines * LH } end, free = function() end,
                 paintTo = function() end } end },
    ["ui/widget/textwidget"] = { new = function() return { getSize = function() return { h = LH } end,
                 free = function() end, paintTo = function() end } end },
    ["ui/uimanager"] = { setDirty = function() end },
    ["ui/widget/widget"] = Class,
    ["gettext"] = function(s) return s end,
    ["logger"] = { info = function() end, warn = function() end },
    ["pluginaro"] = { register = function() end, build_ext_menu = function() return {} end },
    ["paginmapo"] = { collect_words = function() collect_words_calls = collect_words_calls + 1; return {} end },
}
table.insert(package.searchers, 2, function(name)
    if stubs[name] ~= nil then return function() return stubs[name] end end
end)

local MarginNotes = dofile("main.lua")

local function make(n, long)
    local anns = {}
    for i = 1, n do
        anns[i] = { note = long and string.rep("word ", 30) or ("note " .. i),
                    pos0 = "p" .. i, pos1 = "q" .. i }
    end
    local doc = {
        info = { has_pages = false },
        getCurrentPos = function() return 0 end,
        getPosFromXPointer = function() return 10 end,
        getScreenBoxesFromPositions = function(_, p0)
            local i = tonumber(p0:match("%d+"))
            return { { x = 20, y = 10 + i * 12, w = 100, h = 14 } }
        end,
        getPageMargins = function() return { left = 30, right = 200, top = 20, bottom = 20 } end,
    }
    local plugin = MarginNotes:new{ ui = { document = doc, annotation = { annotations = anns } } }
    return plugin
end

local function paint(plugin)
    local rects = {}
    local bb = { paintRect = function(_, x, y, w, h, color)
        if color == 0 then rects[#rects + 1] = { x = x, y = y, w = w, h = h } end
    end }
    plugin:paintTo(bb, 0, 0)
    return rects
end

local function no_overlap(rects, label)
    table.sort(rects, function(a, b) return a.y < b.y end)
    for i = 1, #rects do
        check(label .. ": inside the screen", rects[i].y >= 0 and rects[i].y + rects[i].h <= SH, rects[i].y)
        if i > 1 then check(label .. ": no overlap", rects[i].y >= rects[i - 1].y + rects[i - 1].h, i) end
    end
end

-- few notes: all drawn
local p = make(3, false)
p:_update_items()
local r = paint(p)
check("3 notes drawn", #r == 3 and p._hidden == 0)
no_overlap(r, "3 notes")
check("notes start at the page margin edge", r[1].x == (SW - 200) + 10, r[1].x)
check("margins used, no word scan", collect_words_calls == 0)

-- far too many long notes: one line each, rest hidden, never overlapping
p = make(60, true)
p:_update_items()
r = paint(p)
check("60 long notes: some drawn, rest counted", #r > 0 and p._hidden > 0 and p._hidden + (#r - 1) == 60,
    #r .. "/" .. p._hidden)
no_overlap(r, "60 notes")

-- note_targets: only the page, in order
p = make(5, false)
local t = p:_note_targets()
check("targets sorted", #t == 5 and t[1] == "p1" and t[5] == "p5")

-- no margins from the document: falls back to the word scan, then to 78%
local q = make(2, false)
q.ui.document.getPageMargins = function() error("n/a") end
q:_update_items()
check("fallback: word scan tried", collect_words_calls == 1)
check("fallback: 78% of the screen", q._nx == math.floor(SW * 0.78) + 10, q._nx)

if fails > 0 then print(fails .. " failure(s)"); os.exit(1) end
print("main_test: ok")
