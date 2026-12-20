--[[
Marjenoti — KOReader plugin.

Shows annotation notes in the right page margin next to their highlights.
Notes are pinned to the highlight's top edge, left-aligned to the margin,
and stack without overlapping. An "L" hairline rule anchors each note like
a gloss in a critical edition.
]]

local Blitbuffer    = require("ffi/blitbuffer")
local DataStorage   = require("datastorage")
local Device        = require("device")
local Font          = require("ui/font")
local LuaSettings   = require("luasettings")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget    = require("ui/widget/textwidget")
local UIManager     = require("ui/uimanager")
local Widget        = require("ui/widget/widget")
local _             = require("gettext")
local Screen        = Device.screen
local Pluginaro     = require("pluginaro")
local logger        = require("logger")
local Layout        = require("marjenoti_layout")

-- ── Font defaults ─────────────────────────────────────────────────────────────
local DEFAULT_FONT_SIZE = 11

-- Find the best available serif at module load time.
-- Priority: e-ink-optimised → scholarly → general serif → fallback.
local _FALLBACK_FACE, DEFAULT_FONT_NAME
do
    local candidates = {
        "Literata",          -- designed for e-ink readers
        "Bookerly",          -- Amazon's Kindle reading font
        "Brill",             -- scholarly, optimised for small academic text
        "Cardo",             -- scholarly, classical languages
        "Crimson Pro",
        "Lora",
        "Alegreya",
        "Vollkorn",
        "Cormorant Garamond",
        "Bitter",
        "Merriweather",
        "Old Standard TT",
        "DejaVu Serif",
        "Tinos",
        "NotoSerif",         -- KOReader built-in key (no space)
        "Noto Serif",
        "FreeSerif",
        "infofont",
    }
    for _, candidate in ipairs(candidates) do
        local ok, face = pcall(function() return Font:getFace(candidate, DEFAULT_FONT_SIZE) end)
        if ok and face then
            _FALLBACK_FACE    = face
            DEFAULT_FONT_NAME = candidate
            break
        end
    end
    if not _FALLBACK_FACE then
        _FALLBACK_FACE    = Font:getFace("infofont", DEFAULT_FONT_SIZE)
        DEFAULT_FONT_NAME = "infofont"
    end
    -- Font:getFace falls back to a SUBSTRING search over the installed font
    -- files, so a candidate wins when some file name contains it (names with
    -- a space, e.g. "Crimson Pro", never match).  Log the winner so the
    -- choice can be checked in crash.log on a device.
    logger.info("marjenoti: default note font =", DEFAULT_FONT_NAME)
end

-- ── Layout constants ──────────────────────────────────────────────────────────
local MAX_LINES  = 6   -- maximum lines per note box
local NOTE_V_GAP = 4   -- min vertical gap between stacked note boxes (px)
local VRULE_W    = 4   -- left vertical rule (px)
local HRULE_W    = 2   -- top horizontal border (px)
local RULE_GAP   = 9   -- space between left rule and note text (px)
local PAD_V      = 7   -- top and bottom padding inside box (px)
local PAD_R      = 5   -- right padding inside box (px)
local LEFT_GAP   = 10  -- gap from text-block right edge to note box (px)
local RIGHT_GAP  = 12  -- gap from note box to screen right edge (px)
local COLLAPSED_MARK = "…"

local function sanitize(s)
    return (s:gsub("[\r\n\t]+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- ── Widget ────────────────────────────────────────────────────────────────────

local MarginNotes = Widget:extend{
    name        = "marjenoti",
    is_doc_only = true,
    _placed     = nil,   -- notes to draw: { item, y, bh, text_h, collapsed }
    _hidden     = 0,     -- how many notes did not fit in the margin
    _marker_y   = nil,   -- where the "+N" marker goes (when _hidden > 0)
    _nx         = nil,
    _note_w     = nil,
    _line_h     = nil,
    _face       = nil,
    _font_name  = nil,
    _font_size  = nil,
    settings    = nil,
}

function MarginNotes:init()
    self._placed = {}
    self.settings   = LuaSettings:open(DataStorage:getSettingsDir() .. "/marjenoti.lua")
    self._font_name = self.settings:readSetting("font_name") or DEFAULT_FONT_NAME
    self._font_size = self.settings:readSetting("font_size") or DEFAULT_FONT_SIZE
    self:_apply_font()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    -- Integration C (pluginaro): let visel jump between margin notes (key N).
    -- Direction of data flow is the reverse of provide/call_provided: the
    -- host (visel) owns the key event, the provider (marjenoti) owns the
    -- data. The registration itself carries the implementation —
    -- `get_targets` is stored in the registry entry and the host reads it
    -- lazily via Pluginaro.list_for("visel"), so no provide round-trip is
    -- needed. Re-registration on every document open silently replaces the
    -- entry (fresh closure captures the current instance — last writer wins).
    local plugin_self = self
    Pluginaro.register("visel", {
        id              = "note_jump",
        provider        = "marjenoti",
        section         = "extensions",
        menu_location   = "host",
        label           = "Skok do notatek marjenoti (klawisz N)",
        default_enabled = false,
        get_targets     = function(page_ctx) -- luacheck: ignore page_ctx
            return plugin_self:_note_targets()
        end,
    })
end

function MarginNotes:_apply_font()
    self._line_h = nil  -- invalidate cached line height
    local ok, face = pcall(function() return Font:getFace(self._font_name, self._font_size) end)
    if ok and face then
        self._face = face
    else
        self._face = _FALLBACK_FACE
    end
end

function MarginNotes:onReaderReady()
    self.view = self.ui.view
    self.view:registerViewModule("marjenoti", self)
    self:_update_items()
end

function MarginNotes:_line_height()
    if not self._line_h then
        local p = TextWidget:new{ text = "A", face = self._face }
        self._line_h = p:getSize().h
        p:free()
    end
    return self._line_h
end

----------------------------------------------------------------------
-- Pre-compute note positions (doc API allowed here)
----------------------------------------------------------------------

function MarginNotes:_text_block_right(doc, sh, sw)
    -- Reflowable docs (CRE): the right page margin the document is laid out
    -- with (stable, and the same on every page).  Scanning the words of the
    -- page (paginmapo.collect_words) stops after a fixed number of words, so
    -- on a page with more of them (two columns, small type) it never saw the
    -- right column; it stays only as a fallback if the margins are not
    -- available.  Last resort: 78% of the screen (paged docs, PDF).
    if doc.info and not doc.info.has_pages then
        local ok_m, margins = pcall(function() return doc:getPageMargins() end)
        local right = ok_m and Layout.text_block_right(margins, sw)
        if right then return right end

        local ok_ws, WordSource = pcall(require, "paginmapo")
        if ok_ws then
            local ok, words = pcall(WordSource.collect_words, doc, sh)
            if ok and words and #words > 0 then
                local max_right = 0
                for _, w in ipairs(words) do
                    local b = w.sbox
                    if b and b.x + b.w > max_right then
                        max_right = b.x + b.w
                    end
                end
                if max_right > 0 then return max_right end
            end
        end
    end
    return math.floor(sw * 0.78)
end

function MarginNotes:_reset_layout()
    self._placed   = {}
    self._hidden   = 0
    self._marker_y = nil
    self._nx       = nil
    self._note_w   = nil
end

function MarginNotes:_update_items()
    self:_reset_layout()

    local ui  = self.ui
    local doc = ui and ui.document
    if not doc then return end
    local anns = ui.annotation and ui.annotation.annotations
    if not anns then return end

    local sh = Screen:getHeight()
    local sw = Screen:getWidth()
    local lh = self:_line_height()

    -- Only the annotations of the current page reach the document's box API.
    local raw = Layout.collect_notes(anns, doc, { screen_h = sh, sanitize = sanitize })
    if #raw == 0 then return end

    -- Right edge of the page TEXT BLOCK, not of the selection boxes.
    -- A short mid-line highlight must not pull the note into the running text.
    local text_right = self:_text_block_right(doc, sh, sw)
    local margin_w   = sw - text_right
    local note_w     = margin_w - LEFT_GAP - RIGHT_GAP
    if note_w < 40 then return end
    local nx     = text_right + LEFT_GAP
    local text_w = note_w - VRULE_W - RULE_GAP - PAD_R

    local items = {}
    for _, r in ipairs(raw) do
        local tw = TextBoxWidget:new{ text = r.note, face = self._face, width = text_w }
        local actual_h = math.min(tw:getSize().h, MAX_LINES * lh)
        tw:free()
        table.insert(items, {
            y_top  = r.y_top,
            note   = r.note,
            text_h = actual_h,
            bh     = actual_h + PAD_V * 2,
        })
    end
    table.sort(items, function(a, b) return a.y_top < b.y_top end)

    -- Stack them without overlap: too many for the margin → the long ones are
    -- cut to one line, and if that is not enough the last ones are left out
    -- and a "+N" marker says so.
    local laid = Layout.place(items, {
        screen_h = sh, gap = NOTE_V_GAP, pad_v = PAD_V,
        line_h = lh, marker_h = lh + PAD_V * 2,
    })
    self._placed   = laid.placed
    self._hidden   = laid.hidden
    self._marker_y = laid.marker_y
    self._nx       = nx
    self._note_w   = note_w
end

-- Integration C (pluginaro): sorted xpointers of note-carrying annotations
-- visible on the current page, in screen order (top→bottom, then
-- left→right). Consumed by visel's note_jump (key N) via the registry's
-- get_targets hook. Same page filter as _update_items, but returns
-- positions (ann.pos0) instead of layout boxes.
function MarginNotes:_note_targets()
    local ui  = self.ui
    local doc = ui and ui.document
    if not doc then return {} end
    local anns = ui.annotation and ui.annotation.annotations
    if not anns then return {} end

    local raw = Layout.collect_notes(anns, doc, { screen_h = Screen:getHeight() })
    table.sort(raw, function(a, b)
        if a.y_top ~= b.y_top then return a.y_top < b.y_top end
        return a.x_left < b.x_left
    end)
    local out = {}
    for _, r in ipairs(raw) do out[#out + 1] = r.pos0 end
    return out
end

function MarginNotes:onPageUpdate()    self:_update_items() end
function MarginNotes:onPosUpdate()     self:_update_items() end
function MarginNotes:onUpdatePos()     self:_update_items() end

function MarginNotes:onAnnotationsModified()
    self:_update_items()
    if self.view then UIManager:setDirty(self.view.dialog, "partial") end
end

function MarginNotes:onCloseDocument()
    self:_reset_layout()
end

----------------------------------------------------------------------
-- Drawing (no doc API calls here)
----------------------------------------------------------------------

function MarginNotes:paintTo(bb, x, y)
    local nx     = self._nx
    local note_w = self._note_w
    if not nx or not note_w then return end

    -- positions were worked out in _update_items; this only draws
    for _, p in ipairs(self._placed or {}) do
        self:_draw_note(bb, x, y, nx, note_w, p.y, p.bh, p.item, p.text_h, p.collapsed)
    end
    if self._hidden > 0 and self._marker_y then
        self:_draw_marker(bb, x, y, nx, note_w, self._marker_y, self._hidden)
    end
end

function MarginNotes:_draw_note(bb, x, y, nx, note_w, ay, bh, item, text_h, collapsed)
    -- white background
    bb:paintRect(x + nx, y + ay, note_w, bh, Blitbuffer.COLOR_WHITE)

    -- hairline left rule (full height)
    bb:paintRect(x + nx, y + ay, VRULE_W, bh, Blitbuffer.COLOR_BLACK)

    -- hairline top rule — "L" corner, like a critical-edition gloss mark
    bb:paintRect(x + nx, y + ay, note_w, HRULE_W, Blitbuffer.COLOR_BLACK)

    -- note text (a note cut to one line ends in an ellipsis)
    local text_w = note_w - VRULE_W - RULE_GAP - PAD_R
    local tw = TextBoxWidget:new{
        text   = item.note,
        face   = self._face,
        width  = text_w,
        height = text_h or item.text_h,
        height_overflow_show_ellipsis = collapsed and true or nil,
    }
    tw:paintTo(bb, x + nx + VRULE_W + RULE_GAP, y + ay + PAD_V)
    tw:free()
end

-- "+N": N more notes on this page did not fit in the margin.
function MarginNotes:_draw_marker(bb, x, y, nx, note_w, ay, hidden)
    local bh = self:_line_height() + PAD_V * 2
    bb:paintRect(x + nx, y + ay, note_w, bh, Blitbuffer.COLOR_WHITE)
    bb:paintRect(x + nx, y + ay, VRULE_W, bh, Blitbuffer.COLOR_BLACK)
    bb:paintRect(x + nx, y + ay, note_w, HRULE_W, Blitbuffer.COLOR_BLACK)
    local tw = TextWidget:new{ text = "+" .. tostring(hidden) .. " " .. COLLAPSED_MARK, face = self._face }
    tw:paintTo(bb, x + nx + VRULE_W + RULE_GAP, y + ay + PAD_V)
    tw:free()
end

----------------------------------------------------------------------
-- Menu
----------------------------------------------------------------------

function MarginNotes:_font_list()
    -- Enumerate all fonts KOReader has registered (bundled + user-imported),
    -- sorted alphabetically. This mirrors what KOReader's own font picker shows.
    -- Font.fonts no longer exists in current KOReader (its absence crashed the
    -- whole app every time the main menu opened): the registered names are the
    -- keys of Font.fontmap, and the files on disk come from FontList.
    local seen, names = {}, {}
    local function add(name)
        if type(name) == "string" and name ~= "" and not seen[name] then
            seen[name] = true
            table.insert(names, name)
        end
    end
    for name, _ in pairs(Font.fonts or Font.fontmap or {}) do add(name) end
    local ok, FontList = pcall(require, "fontlist")
    if ok and FontList and FontList.getFontList then
        local ok_l, list = pcall(FontList.getFontList, FontList)
        if ok_l and type(list) == "table" then
            for _, path in ipairs(list) do add(tostring(path):match("([^/]+)$")) end
        end
    end
    table.sort(names)
    return names
end

function MarginNotes:addToMainMenu(menu_items)
    local font_items = {}
    for _, name in ipairs(self:_font_list()) do
        local n = name
        table.insert(font_items, {
            text = n,
            checked_func = function() return self._font_name == n end,
            callback = function()
                self._font_name = n
                self.settings:saveSetting("font_name", n)
                self.settings:flush()
                self:_apply_font()
                self:_update_items()
                if self.view then UIManager:setDirty(self.view.dialog, "partial") end
            end,
        })
    end

    local size_items = {}
    for _, sz in ipairs({ 9, 10, 11, 12, 13, 14 }) do
        local s = sz
        table.insert(size_items, {
            text = tostring(s),
            checked_func = function() return self._font_size == s end,
            callback = function()
                self._font_size = s
                self.settings:saveSetting("font_size", s)
                self.settings:flush()
                self:_apply_font()
                self:_update_items()
                if self.view then UIManager:setDirty(self.view.dialog, "partial") end
            end,
        })
    end

    local sub_items = {
        {
            text           = _("Note font"),
            sub_item_table = font_items,
        },
        {
            text           = _("Font size"),
            sub_item_table = size_items,
        },
    }

    local ext_rows = Pluginaro.build_ext_menu("marjenoti")
    if #ext_rows > 0 then
        table.insert(sub_items, {
            text = _("Extensions"),
            sub_item_table = ext_rows,
        })
    end

    menu_items.marjenoti = {
        text           = _("Marjenoti"),
        sorting_hint   = "more_tools",
        sub_item_table = sub_items,
    }
end

function MarginNotes:onFlushSettings()
    if self.settings then self.settings:flush() end
end

return MarginNotes
