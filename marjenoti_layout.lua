--[[
  marjenoti_layout — pure Lua logic of marjenoti (no KOReader modules, so it
  runs under plain `lua`; see tests/layout_test.lua):

    * which annotations are worth asking the document about (TASK-28 #2)
    * where the text block ends, i.e. where the margin notes start (#3)
    * stacking the notes in the margin without overlap (#1)
--]]

local Layout = {}

----------------------------------------------------------------------
-- Annotations on the current page (#2)
----------------------------------------------------------------------

-- getScreenBoxesFromPositions is expensive, so — like KOReader's own
-- highlight drawing — ask first, cheaply, whether the annotation lies in the
-- visible part of the document (positions are y offsets in document pixels).
-- Annotations whose position cannot be told are kept (the box call decides).
function Layout.on_screen(doc, ann, top, bottom)
    local ok, spos, epos = pcall(function()
        return doc:getPosFromXPointer(ann.pos0), doc:getPosFromXPointer(ann.pos1)
    end)
    if not ok or type(spos) ~= "number" or type(epos) ~= "number" then return true end
    return spos <= bottom and epos >= top
end

-- The notes of the current page: for each annotation with a note and both
-- positions that really is on screen → { pos0, y_top, x_left, note }.
--   o.screen_h  height of the screen; o.sanitize(note)  text clean-up
-- Only annotations passing the cheap position test reach the (expensive)
-- box call, so a page turn costs per-page work, not per-book work.
function Layout.collect_notes(anns, doc, o)
    local out = {}
    local top, bottom
    local ok_pos, cur = pcall(function() return doc:getCurrentPos() end)
    if ok_pos and type(cur) == "number" then
        local pages = 1
        if doc.getVisiblePageCount then
            local okp, n = pcall(function() return doc:getVisiblePageCount() end)
            if okp and type(n) == "number" and n > 1 then pages = n end
        end
        top, bottom = cur, cur + o.screen_h * pages
    end
    for _, ann in pairs(anns) do
        if ann.note and ann.note ~= "" and ann.pos0 and ann.pos1
           and (not top or type(ann.pos0) ~= "string" or Layout.on_screen(doc, ann, top, bottom)) then
            local ok, boxes = pcall(function()
                return doc:getScreenBoxesFromPositions(ann.pos0, ann.pos1, true)
            end)
            if ok and boxes and #boxes > 0 then
                local y_min, x_min, y_max = math.huge, math.huge, -math.huge
                for _, b in ipairs(boxes) do
                    if b.y < y_min then y_min = b.y; x_min = b.x end
                    if b.y + b.h > y_max then y_max = b.y + b.h end
                end
                if y_max > 0 and y_min < o.screen_h then
                    out[#out + 1] = {
                        pos0   = ann.pos0,
                        y_top  = y_min,
                        x_left = x_min,
                        note   = o.sanitize and o.sanitize(ann.note) or ann.note,
                    }
                end
            end
        end
    end
    return out
end

----------------------------------------------------------------------
-- Right edge of the text block (#3)
----------------------------------------------------------------------

-- From the page margin the document is laid out with, not from the words on
-- the page: a scan of the words stops after a fixed number of them, and on a
-- page that holds more (two columns, small type) it never reaches the right
-- column — the notes then landed on top of it.  `margins` is the table of
-- CreDocument:getPageMargins() ({left, right, top, bottom} in screen
-- pixels); returns nil when it says nothing usable.
function Layout.text_block_right(margins, screen_w)
    if type(margins) ~= "table" then return nil end
    local right = margins.right
    if type(right) ~= "number" or right < 0 or right >= screen_w then return nil end
    return screen_w - right
end

----------------------------------------------------------------------
-- Stacking the notes (#1)
----------------------------------------------------------------------

-- Positions for the first `count` boxes (heights hs, wished tops `tops`,
-- sorted by top) inside [0, hi] with `gap` between neighbours: pushed down
-- where they collide, then pushed back up from the bottom edge.  Returns the
-- list of y, or nil when they do not fit.
local function pack(tops, hs, count, hi, gap)
    local ys = {}
    local prev_bottom
    for i = 1, count do
        local y = tops[i]
        if y < 0 then y = 0 end
        if prev_bottom and y < prev_bottom + gap then y = prev_bottom + gap end
        ys[i] = y
        prev_bottom = y + hs[i]
    end
    local limit = hi
    for i = count, 1, -1 do
        if ys[i] + hs[i] > limit then ys[i] = limit - hs[i] end
        limit = ys[i] - gap
    end
    if count > 0 and ys[1] < 0 then return nil end
    return ys
end

-- items: sorted by y_top, each { y_top, bh (box height), text_h }.
--   o.screen_h, o.gap (between boxes), o.pad_v, o.line_h (one text line),
--   o.marker_h (height of the "+N" box).
-- Returns { placed = { {item, y, bh, text_h, collapsed}, ... },
--           hidden = N, marker_y = y or nil }.
-- When the notes do not fit at full height the longest ones are cut to one
-- line, one by one, until they do; when even that is too much, the last ones
-- are left out and a marker says how many.  Boxes never overlap.
function Layout.place(items, o)
    local n = #items
    local sh, gap = o.screen_h, o.gap
    local tops, full_h, short_h, short_text = {}, {}, {}, {}
    local one_line_bh = o.line_h + 2 * o.pad_v
    for i, it in ipairs(items) do
        tops[i] = it.y_top
        full_h[i] = it.bh
        short_h[i] = math.min(it.bh, one_line_bh)
        short_text[i] = math.min(it.text_h, o.line_h)
    end

    local function result(hs, count, ys, collapsed, hidden)
        local placed = {}
        for i = 1, count do
            local col = collapsed[i] == true
            placed[i] = {
                item = items[i], y = ys[i], bh = hs[i],
                text_h = col and short_text[i] or items[i].text_h,
                collapsed = col,
            }
        end
        return { placed = placed, hidden = hidden or 0,
                 marker_y = hidden and hidden > 0 and (sh - o.marker_h) or nil }
    end

    if n == 0 then return { placed = {}, hidden = 0 } end

    -- 1. everything at full height
    local ys = pack(tops, full_h, n, sh, gap)
    if ys then return result(full_h, n, ys, {}) end

    -- 2. cut the notes to one line, those that gain most first
    local order = {}
    for i = 1, n do order[i] = i end
    table.sort(order, function(a, b)
        local ga, gb = full_h[a] - short_h[a], full_h[b] - short_h[b]
        if ga ~= gb then return ga > gb end
        return a < b
    end)
    local hs, collapsed = {}, {}
    for i = 1, n do hs[i] = full_h[i] end
    for _, i in ipairs(order) do
        if full_h[i] > short_h[i] then
            hs[i] = short_h[i]
            collapsed[i] = true
            ys = pack(tops, hs, n, sh, gap)
            if ys then return result(hs, n, ys, collapsed) end
        end
    end

    -- 3. still too much: keep the first k (one line each), mark the rest
    local hi = sh - o.marker_h - gap
    for k = n - 1, 0, -1 do
        ys = pack(tops, hs, k, hi, gap)
        if ys then return result(hs, k, ys, collapsed, n - k) end
    end
    return { placed = {}, hidden = n, marker_y = sh - o.marker_h }
end

return Layout
