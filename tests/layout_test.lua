-- Tests of marjenoti_layout.lua (pure Lua, no KOReader).
-- Run from the plugin directory:  lua tests/layout_test.lua
package.path = "./?.lua;" .. package.path
local Layout = require("marjenoti_layout")

local fails = 0
local function check(name, cond, extra)
    if not cond then fails = fails + 1; print("FAIL: " .. name .. (extra and (" — " .. tostring(extra)) or "")) end
end

local SH, GAP, PAD, LH, MARKER = 1000, 4, 7, 20, 34
local function opts() return { screen_h = SH, gap = GAP, pad_v = PAD, line_h = LH, marker_h = MARKER } end
local function note(y_top, lines)
    local text_h = lines * LH
    return { y_top = y_top, text_h = text_h, bh = text_h + 2 * PAD }
end

-- no overlap, inside the screen, in order; with a marker nothing below it
local function well_formed(r, label)
    local prev_bottom = -math.huge
    for i, p in ipairs(r.placed) do
        check(label .. ": #" .. i .. " inside the screen", p.y >= 0 and p.y + p.bh <= SH, p.y .. "+" .. p.bh)
        check(label .. ": #" .. i .. " no overlap", p.y >= prev_bottom + GAP or i == 1, p.y .. " vs " .. prev_bottom)
        prev_bottom = p.y + p.bh
    end
    if r.hidden > 0 then
        check(label .. ": marker below the last note", r.marker_y and prev_bottom + GAP <= r.marker_y and r.marker_y + MARKER <= SH)
    end
end

-- 1. few notes: unchanged (pinned to their tops, pushed down only on collision)
do
    local items = { note(100, 2), note(110, 1), note(600, 3) }
    local r = Layout.place(items, opts())
    well_formed(r, "few")
    check("few: nothing hidden or cut", r.hidden == 0 and #r.placed == 3
        and not r.placed[1].collapsed and not r.placed[2].collapsed and not r.placed[3].collapsed)
    check("few: first on its top", r.placed[1].y == 100)
    check("few: second pushed below the first", r.placed[2].y == 100 + items[1].bh + GAP)
    check("few: far note stays on its top", r.placed[3].y == 600)
end

-- 2. a note low on the page is pulled up so it fits
do
    local r = Layout.place({ note(990, 2) }, opts())
    well_formed(r, "low")
    check("low: pulled up to the bottom edge", r.placed[1].y + r.placed[1].bh == SH)
end

-- 3. too much for full height, fits when long notes are cut to one line
do
    local items = {}
    for i = 1, 12 do items[i] = note(i * 10, 6) end   -- 12 * (120+14+4) = 1656 > 1000
    local r = Layout.place(items, opts())
    well_formed(r, "cut")
    check("cut: all 12 still shown", r.hidden == 0 and #r.placed == 12)
    local cut = 0
    for _, p in ipairs(r.placed) do
        if p.collapsed then cut = cut + 1; check("cut: one-line height", p.bh == LH + 2 * PAD and p.text_h == LH) end
    end
    check("cut: some, not necessarily all, were cut", cut > 0 and cut <= 12)
end

-- 4. still too much: the last ones are left out and counted
do
    local items = {}
    for i = 1, 40 do items[i] = note(i * 5, 3) end   -- 40 * (34+4) = 1520 even at one line
    local r = Layout.place(items, opts())
    well_formed(r, "hide")
    check("hide: some hidden", r.hidden > 0 and r.hidden + #r.placed == 40, r.hidden)
    check("hide: marker present", r.marker_y == SH - MARKER)
    check("hide: the first notes are the ones kept", r.placed[1].item == items[1])
    -- as many as fit: one more would not
    local k = #r.placed
    local rest = SH - MARKER - GAP
    check("hide: maximal", (k + 1) * (LH + 2 * PAD) + k * GAP > rest, k)
end

-- 5. a single note taller than the screen
do
    local r = Layout.place({ { y_top = 0, text_h = 5000, bh = 5014 } }, opts())
    well_formed(r, "huge")
    check("huge: cut to a line, shown", #r.placed == 1 and r.placed[1].collapsed)
end

-- 6. empty page; notes starting above the screen
do
    local r = Layout.place({}, opts())
    check("empty", #r.placed == 0 and r.hidden == 0)
    r = Layout.place({ note(-50, 2), note(-40, 2) }, opts())
    well_formed(r, "above")
    check("above: first starts at 0", r.placed[1].y == 0)
end

-- 7. exact fit at full height is not cut
do
    local per = note(0, 4).bh                   -- 94
    local n = math.floor((SH + GAP) / (per + GAP))
    local items = {}
    for i = 1, n do items[i] = note(0, 4) end
    local r = Layout.place(items, opts())
    well_formed(r, "exact")
    check("exact: nothing cut", r.hidden == 0 and not r.placed[1].collapsed)
end

-- ── text block right edge (#3) ────────────────────────────────────────────
check("margin right", Layout.text_block_right({ left = 40, right = 60, top = 10, bottom = 10 }, 1000) == 940)
check("no table", Layout.text_block_right(nil, 1000) == nil)
check("no right", Layout.text_block_right({ left = 5 }, 1000) == nil)
check("margin wider than the screen", Layout.text_block_right({ right = 1000 }, 1000) == nil)
check("negative margin", Layout.text_block_right({ right = -3 }, 1000) == nil)

-- ── annotations of the current page (#2) ──────────────────────────────────
-- A fake book of `n` annotations, each one "paragraph" 100 doc pixels long.
local function fake_book(n, cur_pos, view_h)
    local calls = { boxes = 0, pos = 0 }
    local anns = {}
    for i = 1, n do
        anns[i] = { note = "n" .. i, pos0 = "xp" .. i .. "a", pos1 = "xp" .. i .. "b" }
    end
    local doc = {}
    function doc:getCurrentPos() return cur_pos end
    function doc:getPosFromXPointer(xp)
        calls.pos = calls.pos + 1
        local i, side = xp:match("^xp(%d+)([ab])$")
        return tonumber(i) * 100 + (side == "b" and 80 or 0)
    end
    function doc:getScreenBoxesFromPositions(p0)
        calls.boxes = calls.boxes + 1
        local i = tonumber(p0:match("^xp(%d+)a$"))
        return { { x = 50, y = i * 100 - cur_pos, w = 100, h = 20 } }
    end
    return anns, doc, calls
end

do
    local anns, doc, calls = fake_book(400, 20000, 800)   -- page shows doc y 20000..20800
    local got = Layout.collect_notes(anns, doc, { screen_h = 800 })
    -- annotations 200..208 overlap [20000, 20800]; 208 starts exactly at the
    -- screen's bottom edge, so its box is dropped: 200..207 are drawn
    check("page filter: box call only for the page", calls.boxes <= 10, calls.boxes)
    check("page filter: the page's notes found", #got == 8, #got)
    check("page filter: positions sorted out cheaply", calls.pos == 800, calls.pos)
    local seen = {}
    for _, g in ipairs(got) do seen[g.note] = true end
    check("page filter: right ones", seen.n200 and seen.n207 and not seen.n208 and not seen.n199 and not seen.n209)

    -- without getCurrentPos the old behaviour: every annotation asked about
    local anns2, d2, c2 = fake_book(400, 20000, 800)
    d2.getCurrentPos = function() error("not available") end
    local got2 = Layout.collect_notes(anns2, d2, { screen_h = 800 })
    check("fallback without getCurrentPos: still correct", #got2 == 8 and c2.boxes == 400, c2.boxes)
end

do -- sanitizer applied; empty notes skipped; annotations without positions skipped
    local doc = {
        getCurrentPos = function() return 0 end,
        getPosFromXPointer = function() return 10 end,
        getScreenBoxesFromPositions = function() return { { x = 5, y = 10, w = 10, h = 10 } } end,
    }
    local got = Layout.collect_notes({
        { note = " a\nb ", pos0 = "x", pos1 = "y" },
        { note = "", pos0 = "x", pos1 = "y" },
        { note = "no pos" },
    }, doc, { screen_h = 800, sanitize = function(s) return (s:gsub("%s+", " ")) end })
    check("sanitize + skipping", #got == 1 and got[1].note == " a b " and got[1].x_left == 5 and got[1].pos0 == "x")
end

do -- off-screen box (document says near, boxes say below the screen) is dropped
    local doc = {
        getCurrentPos = function() return 0 end,
        getPosFromXPointer = function() return 10 end,
        getScreenBoxesFromPositions = function() return { { x = 5, y = 900, w = 10, h = 10 } } end,
    }
    local got = Layout.collect_notes({ { note = "a", pos0 = "x", pos1 = "y" } }, doc, { screen_h = 800 })
    check("box below the screen dropped", #got == 0)
end

if fails > 0 then print(fails .. " failure(s)"); os.exit(1) end
print("layout_test: ok")
