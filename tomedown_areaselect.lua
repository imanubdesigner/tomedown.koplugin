--[[
Zotero-style rectangular area selector for tomedown.koplugin.

Allows drawing, moving, and resizing a selection rectangle over any
open page (PDF/DjVu/CBZ or EPUB/rolling):
- Paged documents save an annotation with `pboxes = { page_rect }` and
  `tomedown_snapshot = true` (rendered at up to 4x DPI on export).
- Reflowable (EPUB) documents capture the clean screen region into
  `<sdr>/tomedown_snapshots/snap-<id>.png` and save an annotation
  anchored to the page xpointer with `tomedown_snapshot_file`.

Pure geometry helpers at the top avoid KOReader UI dependencies at
require time so unit tests run in plain Lua / LuaJIT.
]]

local md5 = require("ffi/sha2").md5

local M = {}

local DEFAULT_MIN_SIZE = 20
local DEFAULT_HANDLE_MARGIN = 28

M.DEFAULT_MIN_SIZE = DEFAULT_MIN_SIZE
M.DEFAULT_HANDLE_MARGIN = DEFAULT_HANDLE_MARGIN

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- Normalize two corner points `(x0, y0)` and `(x1, y1)` into `{ x, y, w, h }`,
-- clamped within `bounds` (`{ x, y, w, h }`) and enforcing `min_size`.
function M.normalizeRect(x0, y0, x1, y1, bounds, min_size)
    local ms = tonumber(min_size) or DEFAULT_MIN_SIZE
    local bx = (bounds and tonumber(bounds.x)) or 0
    local by = (bounds and tonumber(bounds.y)) or 0
    local bw = (bounds and tonumber(bounds.w)) or 10000
    local bh = (bounds and tonumber(bounds.h)) or 10000
    if bw < ms then ms = math.max(1, bw) end
    if bh < ms then ms = math.max(1, bh) end

    local left = math.min(x0, x1)
    local top = math.min(y0, y1)
    local right = math.max(x0, x1)
    local bottom = math.max(y0, y1)

    left = clamp(left, bx, bx + bw - ms)
    top = clamp(top, by, by + bh - ms)
    right = clamp(right, left + ms, bx + bw)
    bottom = clamp(bottom, top + ms, by + bh)

    return {
        x = math.floor(left + 0.5),
        y = math.floor(top + 0.5),
        w = math.floor((right - left) + 0.5),
        h = math.floor((bottom - top) + 0.5),
    }
end

--- Hit-test point `(px, py)` against `rect` with `margin` tolerance.
-- @return "tl"|"tr"|"bl"|"br"|"t"|"b"|"l"|"r"|"inside"|"outside"
function M.hitTest(rect, px, py, margin)
    if type(rect) ~= "table" then
        return "outside"
    end
    local m = tonumber(margin) or DEFAULT_HANDLE_MARGIN
    local x0, y0 = rect.x, rect.y
    local x1, y1 = rect.x + rect.w, rect.y + rect.h

    local near_l = math.abs(px - x0) <= m and py >= (y0 - m) and py <= (y1 + m)
    local near_r = math.abs(px - x1) <= m and py >= (y0 - m) and py <= (y1 + m)
    local near_t = math.abs(py - y0) <= m and px >= (x0 - m) and px <= (x1 + m)
    local near_b = math.abs(py - y1) <= m and px >= (x0 - m) and px <= (x1 + m)

    if near_t and near_l then return "tl" end
    if near_t and near_r then return "tr" end
    if near_b and near_l then return "bl" end
    if near_b and near_r then return "br" end
    if near_t then return "t" end
    if near_b then return "b" end
    if near_l then return "l" end
    if near_r then return "r" end

    if px >= x0 and px <= x1 and py >= y0 and py <= y1 then
        return "inside"
    end
    return "outside"
end

--- Apply a drag delta `(dx, dy)` to `rect` for `handle`, clamped to `bounds`.
function M.applyDrag(rect, handle, dx, dy, bounds, min_size)
    local ms = tonumber(min_size) or DEFAULT_MIN_SIZE
    local bx = (bounds and tonumber(bounds.x)) or 0
    local by = (bounds and tonumber(bounds.y)) or 0
    local bw = (bounds and tonumber(bounds.w)) or 10000
    local bh = (bounds and tonumber(bounds.h)) or 10000
    if bw < ms then ms = math.max(1, bw) end
    if bh < ms then ms = math.max(1, bh) end

    local x0, y0 = rect.x, rect.y
    local x1, y1 = rect.x + rect.w, rect.y + rect.h

    if handle == "inside" then
        local w, h = rect.w, rect.h
        local nx = clamp(x0 + dx, bx, bx + bw - w)
        local ny = clamp(y0 + dy, by, by + bh - h)
        return {
            x = math.floor(nx + 0.5),
            y = math.floor(ny + 0.5),
            w = w,
            h = h,
        }
    end

    if handle == "tl" or handle == "l" or handle == "bl" then
        x0 = clamp(x0 + dx, bx, x1 - ms)
    end
    if handle == "tr" or handle == "r" or handle == "br" then
        x1 = clamp(x1 + dx, x0 + ms, bx + bw)
    end
    if handle == "tl" or handle == "t" or handle == "tr" then
        y0 = clamp(y0 + dy, by, y1 - ms)
    end
    if handle == "bl" or handle == "b" or handle == "br" then
        y1 = clamp(y1 + dy, y0 + ms, by + bh)
    end

    return {
        x = math.floor(x0 + 0.5),
        y = math.floor(y0 + 0.5),
        w = math.floor((x1 - x0) + 0.5),
        h = math.floor((y1 - y0) + 0.5),
    }
end

--- Transform a screen rectangle `{ x, y, w, h }` into `(pageno, page_rect)`.
-- `transform_fn` receives `{ x = ..., y = ... }` and returns `{ x, y, page }` or nil.
function M.screenRectToPageRect(srect, transform_fn)
    if type(srect) ~= "table" or type(transform_fn) ~= "function" then
        return nil, nil
    end
    local p0 = transform_fn({ x = srect.x, y = srect.y })
    local p1 = transform_fn({ x = srect.x + srect.w, y = srect.y + srect.h })
    if type(p0) ~= "table" or type(p1) ~= "table" then
        return nil, nil
    end
    local p0_page = tonumber(p0.page)
    local p1_page = tonumber(p1.page)
    if p0_page and p1_page and math.floor(p0_page) ~= math.floor(p1_page) then
        return nil, nil
    end
    local pageno = p0_page or p1_page
    if not pageno then
        return nil, nil
    end
    local x0 = tonumber(p0.x)
    local y0 = tonumber(p0.y)
    local x1 = tonumber(p1.x)
    local y1 = tonumber(p1.y)
    if not (x0 and y0 and x1 and y1) then
        return nil, nil
    end
    local rx = math.min(x0, x1)
    local ry = math.min(y0, y1)
    local rw = math.abs(x1 - x0)
    local rh = math.abs(y1 - y0)
    if rw <= 0 or rh <= 0 then
        return nil, nil
    end
    return math.floor(pageno), { x = rx, y = ry, w = rw, h = rh }
end

--- Adjust nearest edge/corner to `(px, py)` (tap fallback).
local function adjustNearestCorner(rect, px, py, bounds, min_size)
    local x0, y0 = rect.x, rect.y
    local x1, y1 = rect.x + rect.w, rect.y + rect.h
    local cx = (x0 + x1) / 2
    local cy = (y0 + y1) / 2
    if px < cx then x0 = px else x1 = px end
    if py < cy then y0 = py else y1 = py end
    return M.normalizeRect(x0, y0, x1, y1, bounds, min_size)
end

local OverlayClass

local function getOverlayClass()
    if OverlayClass then
        return OverlayClass
    end

    local Blitbuffer = require("ffi/blitbuffer")
    local ButtonTable = require("ui/widget/buttontable")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local Device = require("device")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local Geom = require("ui/geometry")
    local GestureRange = require("ui/gesturerange")
    local InputContainer = require("ui/widget/container/inputcontainer")
    local InputDialog = require("ui/widget/inputdialog")
    local Notification = require("ui/widget/notification")
    local Size = require("ui/size")
    local UIManager = require("ui/uimanager")
    local Screen = Device.screen
    local _ = require("tomedown_i18n")

    local AreaSelectOverlay = InputContainer:extend{
        name = "tomedown_area_select",
        plugin = nil,
        covers_fullscreen = true,
        bg_bb = nil,
    }

    function AreaSelectOverlay:init()
        self._bg_bb = self.bg_bb
        local sw, sh = Screen:getWidth(), Screen:getHeight()
        self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }

        self.button_table = ButtonTable:new{
            width = sw,
            buttons = {{
                {
                    text = _("Cancel"),
                    callback = function() self:onCancel() end,
                },
                {
                    text = _("Capture"),
                    callback = function() self:onCapture(false) end,
                },
                {
                    text = _("Capture + Note"),
                    callback = function() self:onCapture(true) end,
                },
            }},
            zero_sep = true,
            show_parent = self,
        }
        self.button_bar = FrameContainer:new{
            margin = 0,
            bordersize = 0,
            padding = 0,
            background = Blitbuffer.COLOR_WHITE,
            CenterContainer:new{
                dimen = Geom:new{ w = sw, h = self.button_table:getSize().h },
                self.button_table,
            },
        }
        self.bar_h = self.button_bar:getSize().h
        self.bounds = {
            x = 0,
            y = 0,
            w = sw,
            h = math.max(100, sh - self.bar_h),
        }
        self.min_size = Screen:scaleBySize(24)
        self.handle_margin = Screen:scaleBySize(24)
        self.line_size = Size.line.thick or 3
        self.corner_size = Screen:scaleBySize(10)

        local init_w = math.floor(self.bounds.w * 0.6)
        local init_h = math.floor(self.bounds.h * 0.25)
        self.rect = {
            x = math.floor((self.bounds.w - init_w) / 2),
            y = math.floor((self.bounds.h - init_h) / 2),
            w = init_w,
            h = init_h,
        }

        self[1] = self.button_bar

        if Device:isTouchDevice() then
            local draw_range = Geom:new{
                x = self.bounds.x,
                y = self.bounds.y,
                w = self.bounds.w,
                h = self.bounds.h,
            }
            self.ges_events = {
                TouchStart = {
                    GestureRange:new{ ges = "touch", range = draw_range },
                },
                TapAdjust = {
                    GestureRange:new{ ges = "tap", range = draw_range },
                },
                PanRect = {
                    GestureRange:new{ ges = "pan", range = draw_range, rate = 30 },
                },
                PanRelease = {
                    GestureRange:new{ ges = "pan_release", range = draw_range },
                },
                HoldNoop = {
                    GestureRange:new{ ges = "hold", range = draw_range },
                },
                HoldPanRect = {
                    GestureRange:new{ ges = "hold_pan", range = draw_range, rate = 30 },
                },
                HoldRelease = {
                    GestureRange:new{ ges = "hold_release", range = draw_range },
                },
                SwipeRect = {
                    GestureRange:new{ ges = "swipe", range = draw_range },
                },
            }
        end
        if Device:hasKeys() then
            self.key_events.Close = { { Device.input.group.Back } }
            self.key_events.Select = { { "Press" } }
        end
    end

    function AreaSelectOverlay:getSize()
        return self.dimen
    end

    function AreaSelectOverlay:_freeBg()
        if self._bg_bb then
            pcall(self._bg_bb.free, self._bg_bb)
            self._bg_bb = nil
        end
    end

    function AreaSelectOverlay:onCloseWidget()
        self:_freeBg()
    end

    local function drawSelectionRect(self, bb)
        local r = self.rect
        local t = self.line_size
        -- Top, bottom, left, right edges via invertRect for crisp e-ink contrast
        bb:invertRect(r.x, r.y, r.w, t)
        bb:invertRect(r.x, r.y + r.h - t, r.w, t)
        bb:invertRect(r.x, r.y + t, t, math.max(0, r.h - 2 * t))
        bb:invertRect(r.x + r.w - t, r.y + t, t, math.max(0, r.h - 2 * t))

        -- Corner handle squares
        local cs = self.corner_size
        local half = math.floor(cs / 2)
        local corners = {
            { r.x - half, r.y - half },
            { r.x + r.w - half, r.y - half },
            { r.x - half, r.y + r.h - half },
            { r.x + r.w - half, r.y + r.h - half },
        }
        for __, c in ipairs(corners) do
            local cx = math.max(self.bounds.x, math.min(c[1], self.bounds.w - cs))
            local cy = math.max(self.bounds.y, math.min(c[2], self.bounds.h - cs))
            bb:invertRect(cx, cy, cs, cs)
        end
    end

    function AreaSelectOverlay:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        if self._bg_bb then
            bb:blitFrom(self._bg_bb, x, y, 0, 0, self.bounds.w, self.bounds.h)
        end
        drawSelectionRect(self, bb)
        self.button_bar:paintTo(bb, x, y + self.bounds.h)
    end

    local function unionDirtyRegion(self, old_rect, new_rect)
        local pad = (self.corner_size or 10) + (self.line_size or 3) + 4
        local x0 = math.min(old_rect.x, new_rect.x) - pad
        local y0 = math.min(old_rect.y, new_rect.y) - pad
        local x1 = math.max(old_rect.x + old_rect.w, new_rect.x + new_rect.w) + pad
        local y1 = math.max(old_rect.y + old_rect.h, new_rect.y + new_rect.h) + pad
        local bx, by = self.bounds.x, self.bounds.y
        local bx1, by1 = bx + self.bounds.w, by + self.bounds.h
        x0 = clamp(x0, bx, bx1)
        y0 = clamp(y0, by, by1)
        x1 = clamp(x1, x0, bx1)
        y1 = clamp(y1, y0, by1)
        return x0, y0, x1 - x0, y1 - y0
    end

    local function markRectDirty(self, old_rect, new_rect, mode)
        local x0, y0, w, h = unionDirtyRegion(self, old_rect, new_rect)
        UIManager:setDirty(self, mode or "fast", Geom:new{
            x = x0,
            y = y0,
            w = w,
            h = h,
        })
    end

    local function redrawFast(self, old_rect, new_rect)
        local screen_bb = Screen and Screen.bb
        if self._bg_bb and screen_bb then
            local x0, y0, w, h = unionDirtyRegion(self, old_rect, new_rect)
            if w > 0 and h > 0 then
                screen_bb:blitFrom(self._bg_bb, x0, y0, x0, y0, w, h)
                drawSelectionRect(self, screen_bb)
                if Screen.refreshFast then
                    Screen:refreshFast(x0, y0, w, h)
                end
            end
            return
        end
        markRectDirty(self, old_rect, new_rect, "fast")
    end

    function AreaSelectOverlay:onTouchStart(_, ges)
        if not ges or not ges.pos then return false end
        self._touch = {
            start_x = ges.pos.x,
            start_y = ges.pos.y,
            handle = M.hitTest(self.rect, ges.pos.x, ges.pos.y, self.handle_margin),
            orig_rect = {
                x = self.rect.x,
                y = self.rect.y,
                w = self.rect.w,
                h = self.rect.h,
            },
        }
        return false
    end

    function AreaSelectOverlay:onTapAdjust(_, ges)
        if not ges or not ges.pos then return false end
        self._touch = nil
        local old_rect = self.rect
        self.rect = adjustNearestCorner(
            self.rect, ges.pos.x, ges.pos.y, self.bounds, self.min_size)
        markRectDirty(self, old_rect, self.rect, "ui")
        return true
    end

    function AreaSelectOverlay:onPanRect(_, ges)
        if not ges or not ges.pos then return false end
        if not self._drag then
            if self._touch then
                self._drag = self._touch
                self._touch = nil
            else
                local sx = (ges.start_pos and ges.start_pos.x)
                    or (ges.pos.x - (ges.relative and ges.relative.x or 0))
                local sy = (ges.start_pos and ges.start_pos.y)
                    or (ges.pos.y - (ges.relative and ges.relative.y or 0))
                self._drag = {
                    handle = M.hitTest(self.rect, sx, sy, self.handle_margin),
                    start_x = sx,
                    start_y = sy,
                    orig_rect = {
                        x = self.rect.x,
                        y = self.rect.y,
                        w = self.rect.w,
                        h = self.rect.h,
                    },
                }
            end
        end

        local old_rect = self.rect
        local d = self._drag
        if d.handle == "outside" then
            self.rect = M.normalizeRect(
                d.start_x, d.start_y, ges.pos.x, ges.pos.y,
                self.bounds, self.min_size)
        else
            local dx = ges.pos.x - d.start_x
            local dy = ges.pos.y - d.start_y
            self.rect = M.applyDrag(
                d.orig_rect, d.handle, dx, dy, self.bounds, self.min_size)
        end
        redrawFast(self, old_rect, self.rect)
        return true
    end

    function AreaSelectOverlay:onPanRelease()
        self._drag = nil
        self._touch = nil
        UIManager:setDirty(self, "ui")
        return true
    end

    function AreaSelectOverlay:onHoldNoop()
        return true
    end

    function AreaSelectOverlay:onHoldPanRect(_, ges)
        return self:onPanRect(_, ges)
    end

    function AreaSelectOverlay:onHoldRelease()
        return self:onPanRelease()
    end

    function AreaSelectOverlay:onSwipeRect(_, ges)
        self._touch = nil
        if not ges or not ges.pos or not ges.end_pos then
            return true
        end
        local old_rect = self.rect
        local handle = M.hitTest(self.rect, ges.pos.x, ges.pos.y, self.handle_margin)
        if handle == "outside" then
            self.rect = M.normalizeRect(
                ges.pos.x, ges.pos.y, ges.end_pos.x, ges.end_pos.y,
                self.bounds, self.min_size)
        else
            self.rect = M.applyDrag(
                self.rect, handle,
                ges.end_pos.x - ges.pos.x, ges.end_pos.y - ges.pos.y,
                self.bounds, self.min_size)
        end
        self._drag = nil
        markRectDirty(self, old_rect, self.rect, "ui")
        return true
    end

    function AreaSelectOverlay:onClose()
        self:onCancel()
        return true
    end

    function AreaSelectOverlay:onSelect()
        self:onCapture(false)
        return true
    end

    function AreaSelectOverlay:onCancel()
        UIManager:close(self)
        UIManager:setDirty("all", "ui")
    end

    local function promptNote(ui, item, doc_settings)
        local dialog
        dialog = InputDialog:new{
            title = _("Add note to area snapshot"),
            input = item.note or "",
            buttons = {{
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local val = dialog:getInputText()
                        if val and val ~= "" then
                            item.note = val
                            if doc_settings then
                                doc_settings:saveSetting("annotations", ui.annotation.annotations)
                            end
                            ui:handleEvent(require("ui/event"):new("AnnotationsModified", { item }))
                        end
                        UIManager:close(dialog)
                    end,
                },
            }},
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end

    function AreaSelectOverlay:onCapture(with_note)
        local ui = self.plugin and self.plugin.ui
        if not ui or not ui.document or not ui.annotation then
            UIManager:close(self)
            return
        end

        local srect = {
            x = self.rect.x,
            y = self.rect.y,
            w = self.rect.w,
            h = self.rect.h,
        }
        local drawer = (ui.view and ui.view.highlight and ui.view.highlight.saved_drawer) or "lighten"
        local color = (ui.view and ui.view.highlight and ui.view.highlight.saved_color) or "yellow"
        local now = os.date("%Y-%m-%d %H:%M:%S")

        if ui.paging then
            local pageno, prect = M.screenRectToPageRect(srect, function(pos)
                return ui.view:screenToPageTransform(pos)
            end)
            if not pageno or not prect then
                UIManager:show(Notification:new{
                    text = _("Selection is outside the page area"),
                    timeout = 2,
                })
                return
            end
            UIManager:close(self)
            local chapter = ui.toc and ui.toc:getTocTitleByPage(pageno) or nil
            local item = {
                page = pageno,
                pageno = pageno,
                pos0 = { x = prect.x, y = prect.y, page = pageno, tomedown_area = true },
                pos1 = { x = prect.x + prect.w, y = prect.y + prect.h, page = pageno },
                pboxes = { prect },
                text = "",
                drawer = drawer,
                color = color,
                datetime = now,
                chapter = chapter,
                tomedown_snapshot = true,
            }
            ui.annotation:addItem(item)
            if ui.doc_settings then
                ui.doc_settings:saveSetting("annotations", ui.annotation.annotations)
            end
            ui:handleEvent(require("ui/event"):new("AnnotationsModified", { item, nb_highlights_added = 1 }))
            if ui.view and ui.view.highlight and ui.view.highlight.page_boxes then
                ui.view.highlight.page_boxes[pageno] = nil
            end
            UIManager:setDirty("all", "ui")
            UIManager:show(Notification:new{
                text = _("Area snapshot saved"),
                timeout = 2,
            })
            if with_note then
                promptNote(ui, item, ui.doc_settings)
            end
            return
        end

        local Snapshot = require("tomedown_snapshot")
        local Handwritten = require("tomedown_handwritten")
        local sdr_dir = Handwritten.getSidecarDir(ui.document.file)
        if not sdr_dir then
            UIManager:close(self)
            UIManager:setDirty("all", "ui")
            UIManager:show(Notification:new{
                text = _("Could not locate sidecar folder for snapshot"),
                timeout = 3,
            })
            return
        end

        local pageno = (ui.document.getCurrentPage and ui.document:getCurrentPage()) or 1
        local xpointer = (ui.document.getXPointer and ui.document:getXPointer()) or ""
        local seed = string.format("%s:%d:%d:%d:%d:%s",
            tostring(xpointer), srect.x, srect.y, srect.w, srect.h, now)
        local sid = md5(seed):sub(1, 8)
        local rel = "tomedown_snapshots/snap-" .. sid .. ".png"
        local abs_target = sdr_dir .. "/" .. rel

        -- Capture directly from clean _bg_bb before closing/freeing it.
        local src_bb = self._bg_bb
        if not src_bb then
            UIManager:close(self)
            UIManager:setDirty("all", "ui")
            UIManager:forceRePaint()
        end
        local ok_cap = Snapshot.captureScreenRegion(srect, abs_target, src_bb)
        if src_bb then
            UIManager:close(self)
            UIManager:setDirty("all", "ui")
        end
        if not ok_cap then
            UIManager:show(Notification:new{
                text = _("Failed to capture area snapshot"),
                timeout = 3,
            })
            return
        end

        local chapter = ui.toc and ui.toc:getTocTitleByPage(xpointer) or nil
        local item = {
            page = xpointer,
            pageno = pageno,
            pos0 = xpointer,
            pos1 = xpointer,
            text = "",
            drawer = drawer,
            color = color,
            datetime = now,
            chapter = chapter,
            tomedown_snapshot = true,
            tomedown_snapshot_file = rel,
        }
        ui.annotation:addItem(item)
        if ui.doc_settings then
            ui.doc_settings:saveSetting("annotations", ui.annotation.annotations)
        end
        ui:handleEvent(require("ui/event"):new("AnnotationsModified", { item, nb_highlights_added = 1 }))
        UIManager:show(Notification:new{
            text = _("Area snapshot saved"),
            timeout = 2,
        })
        if with_note then
            promptNote(ui, item, ui.doc_settings)
        end
    end

    OverlayClass = AreaSelectOverlay
    return OverlayClass
end

function M.start(plugin)
    local UIManager = require("ui/uimanager")
    local Blitbuffer = require("ffi/blitbuffer")
    local Device = require("device")
    local Cls = getOverlayClass()

    UIManager:forceRePaint()
    local bg_bb
    local screen_bb = Device and Device.screen and Device.screen.bb
    if screen_bb then
        local sw, sh = screen_bb:getWidth(), screen_bb:getHeight()
        local ok_bb, bb = pcall(Blitbuffer.new, sw, sh, screen_bb:getType())
        if ok_bb and bb then
            bb:blitFrom(screen_bb, 0, 0, 0, 0, sw, sh)
            bg_bb = bb
        end
    end

    UIManager:show(Cls:new{ plugin = plugin, bg_bb = bg_bb })
end

return M
