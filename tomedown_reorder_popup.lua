--[[--
E-Ink friendly reorder + visibility toggle modal adapted from FloatDict's
ReorderListPopup / ButtonBarEditor pattern.

Uses Unicode arrow glyphs ("↑", "↓", "✕", "‹", "›") and vector-drawn
checkboxes (no missing glyph issues across Kindle/Kobo fonts). Rebuilds
in place with region-scoped UIManager:setDirty to minimize e-ink flashes.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local _ = require("tomedown_i18n")

local Screen = Device.screen

local function S(v)
    return Screen:scaleBySize(v)
end

local function isColor8(color)
    return type(Blitbuffer.isColor8) == "function" and Blitbuffer.isColor8(color)
end

local function safeGetFace(name, size, fallback)
    if name then
        local ok, face = pcall(Font.getFace, Font, name, size)
        if ok and face then
            return face
        end
    end
    local ok_fb, fb_face = pcall(Font.getFace, Font, fallback or "cfont", size)
    if ok_fb and fb_face then
        return fb_face
    end
    return nil
end

-- Never compare Blitbuffer cdata colors with `== nil` / `~= nil`: in LuaJIT
-- that invokes ffi/blitbuffer's __eq metamethod and crashes on a nil operand.
local function paintFilledRect(bb, c8, x, y, w, h, color)
    if w <= 0 or h <= 0 or not color then
        return
    end
    if c8 then
        bb:paintRect(x, y, w, h, color)
    elseif bb.paintRectRGB32 then
        bb:paintRectRGB32(x, y, w, h, color)
    else
        bb:paintRect(x, y, w, h, color)
    end
end

local function paintRounded(bb, x, y, w, h, color, radius)
    if w <= 0 or h <= 0 or not color then
        return
    end
    local c8 = isColor8(color)
    local r = math.min(radius or 0, math.floor(w / 2), math.floor(h / 2))
    if r > 0 and c8 and bb.paintRoundedRect then
        bb:paintRoundedRect(x, y, w, h, color, r)
    elseif r > 0 and not c8 and bb.paintRoundedRectRGB32 then
        bb:paintRoundedRectRGB32(x, y, w, h, color, r)
    else
        paintFilledRect(bb, c8, x, y, w, h, color)
    end
end

local function paintFrame(bb, x, y, w, h, bw, color, radius)
    if bw <= 0 or w <= 0 or h <= 0 or not color then
        return
    end
    local r = math.min(radius or 0, math.floor(w / 2), math.floor(h / 2))
    if bb.paintBorder then
        bb:paintBorder(x, y, w, h, bw, color, r)
    else
        local c8 = isColor8(color)
        paintFilledRect(bb, c8, x, y, w, bw, color)
        paintFilledRect(bb, c8, x, y + h - bw, w, bw, color)
        paintFilledRect(bb, c8, x, y, bw, h, color)
        paintFilledRect(bb, c8, x + w - bw, y, bw, h, color)
    end
end

-- Crisp vector checkbox (avoids missing Unicode glyphs on Kindle/Kobo fonts).
local function paintCheckbox(bb, x, y, size, checked, fill_color, white, border_color)
    local r = math.max(2, S(4))
    local bw = math.max(1, S(1.5))
    if checked then
        paintRounded(bb, x, y, size, size, fill_color, r)
        local c8 = isColor8(white)
        local t = math.max(2, math.floor(size / 8))
        local x0 = x + math.floor(size * 0.22)
        local y0 = y + math.floor(size * 0.54)
        local xm = x + math.floor(size * 0.42)
        local ym = y + math.floor(size * 0.74)
        local x1 = x + math.floor(size * 0.78)
        local y1 = y + math.floor(size * 0.28)
        local d1 = math.max(1, xm - x0)
        for i = 0, d1 do
            local px = x0 + i
            local py = y0 + math.floor((ym - y0) * i / d1 + 0.5)
            paintFilledRect(bb, c8, px, py - math.floor(t / 2), t, t, white)
        end
        local d2 = math.max(1, x1 - xm)
        for i = 0, d2 do
            local px = xm + i
            local py = ym + math.floor((y1 - ym) * i / d2 + 0.5)
            paintFilledRect(bb, c8, px, py - math.floor(t / 2), t, t, white)
        end
    else
        paintRounded(bb, x, y, size, size, white, r)
        paintFrame(bb, x, y, size, size, bw, border_color or fill_color, r)
    end
end

local function flushSettings()
    if G_reader_settings and type(G_reader_settings.flush) == "function" then
        G_reader_settings:flush()
    end
end

local function widgetSize(w)
    if w and type(w.getSize) == "function" then
        local sz = w:getSize()
        if sz then
            return sz
        end
    end
    return { w = 0, h = 0 }
end

local ReorderPopup = InputContainer:extend{
    name = "tomedown_reorder_popup",
    title = "",
    hint = nil,
    get_rows = nil,
    footer_left = nil,
    on_close = nil,
}

function ReorderPopup:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }

    if Device.isTouchDevice and Device:isTouchDevice() then
        self.ges_events = {
            Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
            Hold = { GestureRange:new{ ges = "hold", range = self.dimen } },
            Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
        }
    end
    if Device.hasKeys and Device:hasKeys()
            and Device.input and Device.input.group and Device.input.group.Back then
        self.key_events = {
            Close = { { Device.input.group.Back } },
        }
    end

    self.border_thickness = (Size.border and Size.border.thin) or 1
    self.border_color = Blitbuffer.COLOR_BLACK
    self.card_radius = S(14)

    self.f_title = safeGetFace("tfont", 19, "cfont")
    self.f_body = safeGetFace("cfont", 16, "smallinfofont")
    self.f_small = safeGetFace("smallinfofont", 13, "cfont")

    self._widgets = {}
    self._hit_boxes = {}
    self._draw_items = {}
    self._rows = {}
    self.page = 1

    self.W = math.min(math.floor(sw * 0.92), S(620))
    self.pad = S(12)
    self.inner_w = self.W - 2 * self.pad

    self.header_h = S(40)
    self.hint_h = self.hint and S(26) or 0
    self.hint_gap = self.hint and S(4) or 0
    self.row_h = S(48)
    self.pager_h = S(44)
    self.footer_h = S(46)

    self:build()
end

function ReorderPopup:computeLayout()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local rows_count = #self._rows
    local max_h = math.floor(sh * 0.88)
    local base_chrome = 2 * self.pad + self.header_h + S(6)
        + self.hint_h + self.hint_gap + S(6) + self.footer_h
    local max_rows = math.max(4, math.min(10,
        math.floor((max_h - base_chrome - self.pager_h) / self.row_h)))
    self.per_page = max_rows
    local show_pager = rows_count > self.per_page
    local pager_space = show_pager and self.pager_h or 0
    local shown_rows = math.max(1, math.min(rows_count, self.per_page))
    self.list_h = shown_rows * self.row_h
    self.H = base_chrome + self.list_h + pager_space
    self.ox = math.floor((sw - self.W) / 2)
    self.oy = math.floor((sh - self.H) / 2)
    self.card = {
        dimen = Geom:new{ x = self.ox, y = self.oy, w = self.W, h = self.H },
    }
    return show_pager
end

function ReorderPopup:keep(widget)
    self._widgets[#self._widgets + 1] = widget
    return widget
end

function ReorderPopup:freeWidgets()
    for __, w in ipairs(self._widgets) do
        if w and type(w.free) == "function" then
            pcall(w.free, w)
        end
    end
    self._widgets = {}
end

function ReorderPopup:textw(text, face, max_width, color)
    return self:keep(TextWidget:new{
        text = text,
        face = face,
        max_width = max_width,
        fgcolor = color or Blitbuffer.COLOR_BLACK,
        padding = 0,
    })
end

function ReorderPopup:addHitBox(x, y, w, h, on_tap, on_hold)
    if on_tap then
        self._hit_boxes[#self._hit_boxes + 1] = {
            x = x,
            y = y,
            w = w,
            h = h,
            on_tap = on_tap,
            on_hold = on_hold,
        }
    end
end

function ReorderPopup:setPage(page)
    local total = math.max(1, math.ceil(#self._rows / self.per_page))
    local target = math.max(1, math.min(total, page))
    if target ~= self.page then
        self.page = target
        self:rebuild()
    end
end

function ReorderPopup:buildRow(row, row_y)
    local black = Blitbuffer.COLOR_BLACK
    local white = Blitbuffer.COLOR_WHITE
    local dark_gray = Blitbuffer.COLOR_DARK_GRAY or black
    local disabled_fg = Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_GRAY_9 or dark_gray
    local light_gray = Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_LIGHT_GRAY or dark_gray
    local rh = self.row_h
    local check_col_w = S(44)
    local check_sz = S(20)
    local arrow_w = S(44)
    local gutter = S(4)

    local locked = row.locked == true
    local checked = locked and (row.checked ~= false) or (row.checked == true)
    local tap_x = self.pad + check_col_w + gutter
    local label_w = math.max(S(40), self.inner_w - check_col_w - gutter - 2 * arrow_w - S(6))
    local label_color = checked and black or dark_gray
    local label_tw = self:textw(row.label or "", self.f_body, label_w, label_color)

    if not locked and row.on_toggle then
        self:addHitBox(self.pad, row_y, check_col_w + gutter + label_w, rh, function()
            row.on_toggle(self)
        end)
    end

    local up_x = self.pad + self.inner_w - 2 * arrow_w
    local down_x = self.pad + self.inner_w - arrow_w
    local up_tw = self:textw("↑", self.f_body, arrow_w, row.can_up and black or disabled_fg)
    local down_tw = self:textw("↓", self.f_body, arrow_w, row.can_down and black or disabled_fg)

    if row.can_up and row.on_up then
        local on_hold_up = row.on_top and function() row.on_top(self) end or nil
        self:addHitBox(up_x, row_y, arrow_w, rh, function()
            row.on_up(self)
        end, on_hold_up)
    end
    if row.can_down and row.on_down then
        local on_hold_down = row.on_bottom and function() row.on_bottom(self) end or nil
        self:addHitBox(down_x, row_y, arrow_w, rh, function()
            row.on_down(self)
        end, on_hold_down)
    end

    local check_fill = locked and disabled_fg or black
    local check_border = locked and disabled_fg or dark_gray
    self._draw_items[#self._draw_items + 1] = function(bb, ox, oy)
        local ry = oy + row_y
        paintCheckbox(
            bb,
            ox + self.pad + math.floor((check_col_w - check_sz) / 2),
            ry + math.floor((rh - check_sz) / 2),
            check_sz,
            checked,
            check_fill,
            white,
            check_border
        )
        local lsz = widgetSize(label_tw)
        label_tw:paintTo(bb, ox + tap_x, ry + math.floor((rh - lsz.h) / 2))
        local usz = widgetSize(up_tw)
        local dsz = widgetSize(down_tw)
        up_tw:paintTo(bb, ox + up_x + math.floor((arrow_w - usz.w) / 2),
            ry + math.floor((rh - usz.h) / 2))
        down_tw:paintTo(bb, ox + down_x + math.floor((arrow_w - dsz.w) / 2),
            ry + math.floor((rh - dsz.h) / 2))
        paintFilledRect(bb, isColor8(light_gray), ox + self.pad, ry + rh - 1,
            self.inner_w, 1, light_gray)
    end
end

function ReorderPopup:buildPager(y, page, total_pages)
    local black = Blitbuffer.COLOR_BLACK
    local dark_gray = Blitbuffer.COLOR_DARK_GRAY or black
    local disabled_fg = Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_GRAY_9 or dark_gray
    local thin = math.max(1, (Size.border and Size.border.thin) or 1)
    local py = y + S(2)
    local btn_w = S(56)
    local btn_h = self.pager_h - S(4)
    local can_prev = page > 1
    local can_next = page < total_pages
    local prev_tw = self:textw("‹", self.f_title, btn_w, can_prev and black or disabled_fg)
    local next_tw = self:textw("›", self.f_title, btn_w, can_next and black or disabled_fg)
    local page_tw = self:textw(string.format("%d / %d", page, total_pages),
        self.f_small, self.inner_w - 2 * btn_w, dark_gray)
    local prev_x = self.pad
    local next_x = self.pad + self.inner_w - btn_w

    if can_prev then
        self:addHitBox(prev_x, py, btn_w, btn_h, function() self:setPage(page - 1) end)
    end
    if can_next then
        self:addHitBox(next_x, py, btn_w, btn_h, function() self:setPage(page + 1) end)
    end

    self._draw_items[#self._draw_items + 1] = function(bb, ox, oy)
        local psz = widgetSize(prev_tw)
        local nsz = widgetSize(next_tw)
        local csz = widgetSize(page_tw)
        paintFrame(bb, ox + prev_x, oy + py, btn_w, btn_h, thin,
            can_prev and black or disabled_fg, S(6))
        prev_tw:paintTo(bb, ox + prev_x + math.floor((btn_w - psz.w) / 2),
            oy + py + math.floor((btn_h - psz.h) / 2))
        page_tw:paintTo(bb, ox + self.pad + math.floor((self.inner_w - csz.w) / 2),
            oy + py + math.floor((btn_h - csz.h) / 2))
        paintFrame(bb, ox + next_x, oy + py, btn_w, btn_h, thin,
            can_next and black or disabled_fg, S(6))
        next_tw:paintTo(bb, ox + next_x + math.floor((btn_w - nsz.w) / 2),
            oy + py + math.floor((btn_h - nsz.h) / 2))
    end

    return y + self.pager_h
end

function ReorderPopup:build()
    self:freeWidgets()
    self._hit_boxes = {}
    self._draw_items = {}
    self._rows = (type(self.get_rows) == "function" and self.get_rows(self)) or {}
    local show_pager = self:computeLayout()

    local black = Blitbuffer.COLOR_BLACK
    local white = Blitbuffer.COLOR_WHITE
    local dark_gray = Blitbuffer.COLOR_DARK_GRAY or black
    local disabled_fg = Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_GRAY_9 or dark_gray
    local light_gray = Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_LIGHT_GRAY or dark_gray
    local thin = math.max(1, (Size.border and Size.border.thin) or 1)

    local y = self.pad

    -- Header
    local close_w = S(44)
    local header_y = y
    local title_tw = self:textw(self.title or "", self.f_title,
        self.inner_w - close_w - S(6), black)
    local close_tw = self:textw("✕", self.f_body, close_w, black)
    local header_line_y = header_y + self.header_h - 1
    self:addHitBox(self.pad + self.inner_w - close_w, header_y, close_w, self.header_h,
        function() self:onClose() end)
    self._draw_items[#self._draw_items + 1] = function(bb, ox, oy)
        local tsz = widgetSize(title_tw)
        local csz = widgetSize(close_tw)
        title_tw:paintTo(bb, ox + self.pad,
            oy + header_y + math.floor((self.header_h - tsz.h) / 2))
        close_tw:paintTo(bb, ox + self.pad + self.inner_w - close_w
            + math.floor((close_w - csz.w) / 2),
            oy + header_y + math.floor((self.header_h - csz.h) / 2))
        paintFilledRect(bb, isColor8(light_gray), ox + self.pad,
            oy + header_line_y, self.inner_w, 1, light_gray)
    end
    y = header_y + self.header_h + S(6)

    -- Optional 1-line hint
    if self.hint_h > 0 then
        local hint_y = y
        local hint_tw = self:textw(self.hint, self.f_small, self.inner_w, dark_gray)
        self._draw_items[#self._draw_items + 1] = function(bb, ox, oy)
            local hsz = widgetSize(hint_tw)
            hint_tw:paintTo(bb, ox + self.pad,
                oy + hint_y + math.floor((self.hint_h - hsz.h) / 2))
        end
        y = y + self.hint_h + self.hint_gap
    end

    -- Rows
    local total_pages = math.max(1, math.ceil(#self._rows / self.per_page))
    self.page = math.max(1, math.min(total_pages, self.page))
    local list_top = y
    local start_idx = (self.page - 1) * self.per_page + 1
    local end_idx = math.min(#self._rows, start_idx + self.per_page - 1)
    for idx = start_idx, end_idx do
        local row_y = list_top + (idx - start_idx) * self.row_h
        self:buildRow(self._rows[idx], row_y)
    end
    y = list_top + self.list_h

    if show_pager then
        y = self:buildPager(y, self.page, total_pages)
    end

    -- Footer
    local fy = y + S(6)
    local fh = self.footer_h
    local done_w = math.max(S(110), math.floor(self.inner_w * 0.36))
    local done_x = self.pad + self.inner_w - done_w
    local done_tw = self:textw(_("Done"), self.f_body, done_w - S(12), white)
    self:addHitBox(done_x, fy, done_w, fh, function()
        self:onClose()
    end)

    local left_tw, left_enabled, left_w
    if self.footer_left then
        left_enabled = true
        if type(self.footer_left.enabled_func) == "function" then
            left_enabled = self.footer_left.enabled_func(self) and true or false
        end
        left_w = math.max(S(110), done_x - self.pad - S(10))
        left_tw = self:textw(self.footer_left.text or "", self.f_small,
            left_w - S(12), left_enabled and black or disabled_fg)
        if left_enabled and self.footer_left.on_tap then
            self:addHitBox(self.pad, fy, left_w, fh, function()
                self.footer_left.on_tap(self)
            end)
        end
    end

    self._draw_items[#self._draw_items + 1] = function(bb, ox, oy)
        if left_tw then
            paintRounded(bb, ox + self.pad, oy + fy, left_w, fh, white, S(8))
            paintFrame(bb, ox + self.pad, oy + fy, left_w, fh, thin,
                left_enabled and black or disabled_fg, S(8))
            local lsz = widgetSize(left_tw)
            left_tw:paintTo(bb, ox + self.pad + math.floor((left_w - lsz.w) / 2),
                oy + fy + math.floor((fh - lsz.h) / 2))
        end
        paintRounded(bb, ox + done_x, oy + fy, done_w, fh, black, S(8))
        local dsz = widgetSize(done_tw)
        done_tw:paintTo(bb, ox + done_x + math.floor((done_w - dsz.w) / 2),
            oy + fy + math.floor((fh - dsz.h) / 2))
    end
end

function ReorderPopup:rebuild()
    self:build()
    UIManager:setDirty(self, function()
        return "ui", self.card.dimen, true
    end)
end

function ReorderPopup:paintTo(bb, x, y)
    local ox = (x or 0) + self.ox
    local oy = (y or 0) + self.oy
    paintRounded(bb, ox, oy, self.W, self.H, Blitbuffer.COLOR_WHITE, self.card_radius)
    for __, draw_fn in ipairs(self._draw_items) do
        draw_fn(bb, ox, oy)
    end
    paintFrame(bb, ox, oy, self.W, self.H,
        self.border_thickness, self.border_color, self.card_radius)
end

function ReorderPopup:hitTest(ges)
    local pos = ges and ges.pos
    if not pos then
        return nil, false
    end
    if self.card and self.card.dimen and pos:notIntersectWith(self.card.dimen) then
        return nil, false
    end
    local lx = pos.x - self.ox
    local ly = pos.y - self.oy
    for idx = #self._hit_boxes, 1, -1 do
        local b = self._hit_boxes[idx]
        if lx >= b.x and lx < b.x + b.w and ly >= b.y and ly < b.y + b.h then
            return b, true
        end
    end
    return nil, true
end

function ReorderPopup:onTap(_arg, ges)
    local box, inside = self:hitTest(ges)
    if not inside then
        return self:onClose()
    end
    if box and box.on_tap then
        box.on_tap()
    end
    return true
end

function ReorderPopup:onHold(_arg, ges)
    local box = self:hitTest(ges)
    if box and box.on_hold then
        box.on_hold()
    end
    return true
end

function ReorderPopup:onSwipe(_arg, ges)
    local __, inside = self:hitTest(ges)
    if not inside then
        return true
    end
    local dir = ges and ges.direction
    if dir == "west" then
        self:setPage(self.page + 1)
    elseif dir == "east" then
        self:setPage(self.page - 1)
    end
    return true
end

function ReorderPopup:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.card.dimen
    end)
end

function ReorderPopup:onClose()
    self:close()
    return true
end

function ReorderPopup:close()
    if self._closed then
        return
    end
    self._closed = true
    flushSettings()
    UIManager:close(self)
    if self.on_close then
        self.on_close()
    end
end

function ReorderPopup:onCloseWidget()
    self._closed = true
    self:freeWidgets()
    UIManager:setDirty(self, function()
        return "partial", self.card.dimen
    end)
end

return ReorderPopup
