--[[--
PW4 Snappy UI Patch (KOReader v2026.03 user patch, Kindle PaperWhite 4 / Rex)

Install to: /mnt/us/koreader/patches/2-pw4-snappy-ui.lua

Disable without deleting by setting `pw4_snappy_ui = false` in settings.reader.lua.

Optimizations (strictly gated on Device.model == "KindlePaperWhite4"):
  1. Region-bound popout closes:
     - TouchMenu:onCloseWidget -> refresh self.dimen with "ui" (no full-screen flashui)
     - Menu:onCloseWidget (when is_popout and dimen) -> refresh popout rect with "ui"
     - ReaderHighlight:onShowHighlightMenu -> replace full-screen "[ui]" with "ui"
       on the highlight dialog region
  2. Smooth, fast highlight dragging:
     - ReaderHighlight:onHoldPan -> refresh union of previous + current selection
       bounding boxes with "fast" (DU) instead of full-screen "ui"
     - ReaderHighlight:onHoldRelease -> run one clean "ui" refresh over the dragged
       highlight region so 16-gray shading stays crisp with zero ghosting
  3. Cap aggressive input lockouts (Input:inhibitInputUntil):
     - true -> 0.25 s (replaces 0.8 s eink lockout on book open)
     - (0.05, 0.25] s -> 0.05 s (prevents dropped rapid bottom-menu taps)
     - leaves false/nil/<=0.05/>0.25 explicit lockouts untouched
  4. Cache KindlePowerD battery/charging IPC (20 s TTL):
     - Memoizes getCapacityHW, isChargingHW, isChargedHW (eliminates 2x LIPC +
       1x sysfs reads on every TouchMenu tap)
     - Invalidates immediately on Charging / NotCharging / Resume / powerd cache
       invalidation events
  5. Memoize FileChooser:getMenuItemMandatory folder counts by path:mtime
     (bounded 512-entry FIFO cache) so browsing /mnt/us over FUSE does not
     re-walk every subfolder on every tap.
--]]--

local function load_module(name)
    local ok, mod = pcall(require, name)
    if ok then return mod end
    return nil
end

local Device = load_module("device")
if type(Device) ~= "table" or Device.model ~= "KindlePaperWhite4" then
    return
end

local disabled = false
pcall(function()
    if G_reader_settings and type(G_reader_settings.isFalse) == "function" then
        disabled = G_reader_settings:isFalse("pw4_snappy_ui")
    end
end)
if disabled then
    return
end

local logger = load_module("logger") or {}
local function log_info(...)
    if type(logger.info) == "function" then
        pcall(logger.info, ...)
    end
end

local Geom = load_module("ui/geometry")

local function is_valid_rect(r)
    return type(r) == "table"
        and type(r.w) == "number" and r.w > 0
        and type(r.h) == "number" and r.h > 0
end

local function get_dialog_rect(widget)
    if type(widget) ~= "table" then return nil end
    if type(widget.movable) == "table" and is_valid_rect(widget.movable.dimen) then
        return widget.movable.dimen
    end
    if is_valid_rect(widget.dimen) then
        return widget.dimen
    end
    return nil
end

local function make_rect(x, y, w, h)
    if type(Geom) == "table" and type(Geom.new) == "function" then
        return Geom:new{ x = x, y = y, w = w, h = h }
    end
    return { x = x, y = y, w = w, h = h }
end

local function union_bbox(a, b)
    if not is_valid_rect(a) then return is_valid_rect(b) and b or nil end
    if not is_valid_rect(b) then return a end
    local ax = a.x or 0
    local ay = a.y or 0
    local bx = b.x or 0
    local by = b.y or 0
    local x1 = math.min(ax, bx)
    local y1 = math.min(ay, by)
    local x2 = math.max(ax + a.w, bx + b.w)
    local y2 = math.max(ay + a.h, by + b.h)
    return make_rect(x1, y1, x2 - x1, y2 - y1)
end

local function get_selection_screen_bbox(rh, sel)
    if type(sel) ~= "table" then return nil end
    local boxes = sel.sboxes or sel.pboxes
    if type(boxes) ~= "table" or #boxes == 0 then return nil end

    local is_paging = type(rh.ui) == "table" and rh.ui.paging
    local page = (type(rh.hold_pos) == "table" and rh.hold_pos.page)
        or (type(sel.pos0) == "table" and sel.pos0.page)
    local has_transform = is_paging and page ~= nil
        and type(rh.view) == "table"
        and type(rh.view.pageToScreenTransform) == "function"

    local min_x, min_y, max_x, max_y
    for i = 1, #boxes do
        local b = boxes[i]
        if type(b) == "table" then
            if has_transform then
                local ok, tb = pcall(rh.view.pageToScreenTransform, rh.view, page, b)
                if ok and type(tb) == "table" then
                    b = tb
                else
                    return nil
                end
            end
            if type(b.x) == "number" and type(b.y) == "number"
                and type(b.w) == "number" and type(b.h) == "number"
                and b.w > 0 and b.h > 0 then
                local x1, y1 = b.x, b.y
                local x2, y2 = b.x + b.w, b.y + b.h
                if not min_x or x1 < min_x then min_x = x1 end
                if not min_y or y1 < min_y then min_y = y1 end
                if not max_x or x2 > max_x then max_x = x2 end
                if not max_y or y2 > max_y then max_y = y2 end
            end
        end
    end
    if not min_x then return nil end

    -- Small pad so antialiased edges / underlines / descenders are never clipped.
    local pad = 4
    local x = math.max(0, math.floor(min_x) - pad)
    local y = math.max(0, math.floor(min_y) - pad)
    local x2 = math.ceil(max_x) + pad
    local y2 = math.ceil(max_y) + pad
    if type(rh.screen_w) == "number" and rh.screen_w > 0 and x2 > rh.screen_w then
        x2 = rh.screen_w
    end
    if type(rh.screen_h) == "number" and rh.screen_h > 0 and y2 > rh.screen_h then
        y2 = rh.screen_h
    end
    local w = x2 - x
    local h = y2 - y
    if w <= 0 or h <= 0 then return nil end
    return make_rect(x, y, w, h)
end

-- =========================================================================
-- 1. Region-bound popout closes (TouchMenu, Menu, ReaderHighlight menu)
-- =========================================================================

pcall(function()
    local TouchMenu = load_module("ui/widget/touchmenu")
    if type(TouchMenu) ~= "table" or type(TouchMenu.onCloseWidget) ~= "function" then
        return
    end
    if TouchMenu._pw4_snappy_close_patched then return end

    local orig_tm_close = TouchMenu.onCloseWidget
    TouchMenu.onCloseWidget = function(self, ...)
        local UIManager = load_module("ui/uimanager")
        if type(UIManager) ~= "table" or type(UIManager.setDirty) ~= "function" then
            return orig_tm_close(self, ...)
        end
        local region = is_valid_rect(self.dimen) and self.dimen or nil
        local orig_set_dirty = UIManager.setDirty
        UIManager.setDirty = function(uimgr, widget, refreshtype, refreshregion, refreshdither)
            if uimgr == UIManager and widget == nil
                and refreshtype == "flashui" and refreshregion == nil then
                return orig_set_dirty(uimgr, nil, "ui", region, refreshdither)
            end
            return orig_set_dirty(uimgr, widget, refreshtype, refreshregion, refreshdither)
        end
        local ok, r1, r2 = pcall(orig_tm_close, self, ...)
        UIManager.setDirty = orig_set_dirty
        if not ok then error(r1) end
        return r1, r2
    end
    TouchMenu._pw4_snappy_close_patched = true
end)

pcall(function()
    local Menu = load_module("ui/widget/menu")
    if type(Menu) ~= "table" or type(Menu.onCloseWidget) ~= "function" then
        return
    end
    if Menu._pw4_snappy_close_patched then return end

    local orig_menu_close = Menu.onCloseWidget
    Menu.onCloseWidget = function(self, ...)
        if not self.is_popout or not is_valid_rect(self.dimen) then
            return orig_menu_close(self, ...)
        end
        local region = (type(self[1]) == "table" and is_valid_rect(self[1].dimen))
            and self[1].dimen or self.dimen
        local UIManager = load_module("ui/uimanager")
        if type(UIManager) ~= "table" or type(UIManager.setDirty) ~= "function" then
            return orig_menu_close(self, ...)
        end
        local orig_set_dirty = UIManager.setDirty
        UIManager.setDirty = function(uimgr, widget, refreshtype, refreshregion, refreshdither)
            if uimgr == UIManager and widget == nil
                and (refreshtype == "ui" or refreshtype == "flashui")
                and refreshregion == nil then
                return orig_set_dirty(uimgr, nil, "ui", region, refreshdither)
            end
            return orig_set_dirty(uimgr, widget, refreshtype, refreshregion, refreshdither)
        end
        local ok, r1, r2 = pcall(orig_menu_close, self, ...)
        UIManager.setDirty = orig_set_dirty
        if not ok then error(r1) end
        return r1, r2
    end
    Menu._pw4_snappy_close_patched = true
end)

pcall(function()
    local ReaderHighlight = load_module("apps/reader/modules/readerhighlight")
    if type(ReaderHighlight) ~= "table" then return end

    -- 1c. ReaderHighlight:onShowHighlightMenu: replace "[ui]" full-screen no-merge
    -- with regional "ui" on highlight_dialog.dimen (or deferred after paintTo).
    if type(ReaderHighlight.onShowHighlightMenu) == "function"
        and not ReaderHighlight._pw4_snappy_show_menu_patched then
        local orig_show_hl_menu = ReaderHighlight.onShowHighlightMenu
        ReaderHighlight.onShowHighlightMenu = function(self, index, ...)
            local UIManager = load_module("ui/uimanager")
            if type(UIManager) ~= "table" or type(UIManager.show) ~= "function" then
                return orig_show_hl_menu(self, index, ...)
            end
            local orig_show = UIManager.show
            UIManager.show = function(uimgr, widget, refreshtype, refreshregion, x, y, refreshdither)
                if uimgr == UIManager and widget ~= nil
                    and widget == self.highlight_dialog and refreshtype == "[ui]" then
                    UIManager.show = orig_show
                    if refreshregion ~= nil then
                        return orig_show(uimgr, widget, "ui", refreshregion, x, y, refreshdither)
                    end
                    local d = get_dialog_rect(widget)
                    if d then
                        return orig_show(uimgr, widget, "ui", d, x, y, refreshdither)
                    end
                    return orig_show(uimgr, widget, function()
                        local dd = get_dialog_rect(widget)
                        if dd then
                            return "ui", dd
                        end
                        return "ui"
                    end, nil, x, y, refreshdither)
                end
                return orig_show(uimgr, widget, refreshtype, refreshregion, x, y, refreshdither)
            end
            local ok, r1, r2 = pcall(orig_show_hl_menu, self, index, ...)
            UIManager.show = orig_show
            if not ok then error(r1) end
            return r1, r2
        end
        ReaderHighlight._pw4_snappy_show_menu_patched = true
    end

    -- =====================================================================
    -- 2. Smooth, fast highlight dragging (onHoldPan + onHoldRelease + clear)
    -- =====================================================================
    if type(ReaderHighlight.clear) == "function"
        and not ReaderHighlight._pw4_snappy_clear_patched then
        local orig_clear = ReaderHighlight.clear
        ReaderHighlight.clear = function(self, clear_id, ...)
            if not clear_id or clear_id == self.clear_id then
                self._pw4_pan_fast_dirty = nil
                self._pw4_pan_dirty_bbox = nil
            end
            return orig_clear(self, clear_id, ...)
        end
        ReaderHighlight._pw4_snappy_clear_patched = true
    end

    if type(ReaderHighlight.onHoldPan) == "function"
        and not ReaderHighlight._pw4_snappy_pan_patched then
        local orig_hold_pan = ReaderHighlight.onHoldPan
        ReaderHighlight.onHoldPan = function(self, arg, ges, ...)
            local UIManager = load_module("ui/uimanager")
            if type(UIManager) ~= "table" or type(UIManager.setDirty) ~= "function" then
                return orig_hold_pan(self, arg, ges, ...)
            end
            local prev_sel = self.selected_text
            local prev_bbox = get_selection_screen_bbox(self, prev_sel)
            local orig_set_dirty = UIManager.setDirty
            UIManager.setDirty = function(uimgr, widget, refreshtype, refreshregion, refreshdither)
                if uimgr == UIManager and widget == self.dialog
                    and refreshtype == "ui" and refreshregion == nil
                    and self.selected_text ~= prev_sel then
                    local curr_bbox = get_selection_screen_bbox(self, self.selected_text)
                    local region = union_bbox(prev_bbox, curr_bbox)
                    if is_valid_rect(region) then
                        self._pw4_pan_fast_dirty = true
                        self._pw4_pan_dirty_bbox = union_bbox(self._pw4_pan_dirty_bbox, region)
                        return orig_set_dirty(uimgr, widget, "fast", region, refreshdither)
                    end
                end
                return orig_set_dirty(uimgr, widget, refreshtype, refreshregion, refreshdither)
            end
            local ok, r1, r2 = pcall(orig_hold_pan, self, arg, ges, ...)
            UIManager.setDirty = orig_set_dirty
            if not ok then error(r1) end
            return r1, r2
        end
        ReaderHighlight._pw4_snappy_pan_patched = true
    end

    if type(ReaderHighlight.onHoldRelease) == "function"
        and not ReaderHighlight._pw4_snappy_release_patched then
        local orig_hold_release = ReaderHighlight.onHoldRelease
        ReaderHighlight.onHoldRelease = function(self, ...)
            if self.clear_id then
                return orig_hold_release(self, ...)
            end
            local pan_dirty = self._pw4_pan_fast_dirty
            local pan_bbox = self._pw4_pan_dirty_bbox
            local pre_bbox = pan_dirty and get_selection_screen_bbox(self, self.selected_text) or nil
            self._pw4_pan_fast_dirty = nil
            self._pw4_pan_dirty_bbox = nil

            local ok, r1, r2 = pcall(orig_hold_release, self, ...)
            if not ok then error(r1) end

            if pan_dirty then
                pcall(function()
                    local UIManager = load_module("ui/uimanager")
                    if type(UIManager) == "table" and type(UIManager.setDirty) == "function" then
                        local post_bbox = get_selection_screen_bbox(self, self.selected_text)
                        local clean_region = union_bbox(union_bbox(pan_bbox, pre_bbox), post_bbox)
                        UIManager:setDirty(self.dialog, "ui", clean_region)
                    end
                end)
            end
            return r1, r2
        end
        ReaderHighlight._pw4_snappy_release_patched = true
    end
end)

-- =========================================================================
-- 3. Fix dropped rapid taps (Input:inhibitInputUntil)
-- =========================================================================

pcall(function()
    local function wrap_inhibit_fn(orig)
        return function(self, arg)
            if arg == true then
                arg = 0.25
            elseif type(arg) == "number" and arg > 0.05 and arg <= 0.25 then
                arg = 0.05
            end
            return orig(self, arg)
        end
    end

    local Input = load_module("device/input")
    if type(Input) == "table"
        and type(rawget(Input, "inhibitInputUntil")) == "function"
        and not rawget(Input, "_pw4_snappy_inhibit_patched") then
        Input.inhibitInputUntil = wrap_inhibit_fn(Input.inhibitInputUntil)
        Input._pw4_snappy_inhibit_patched = true
    end

    -- Also cover a standalone Device.input table that does not inherit from Input.
    if type(Device.input) == "table"
        and type(rawget(Device.input, "inhibitInputUntil")) == "function"
        and not rawget(Device.input, "_pw4_snappy_inhibit_patched") then
        Device.input.inhibitInputUntil = wrap_inhibit_fn(Device.input.inhibitInputUntil)
        Device.input._pw4_snappy_inhibit_patched = true
    end
end)

-- =========================================================================
-- 4. Cache KindlePowerD battery/charging IPC (20 s TTL + event invalidation)
-- =========================================================================

pcall(function()
    local POWERD_CACHE_TTL_S = 20
    local time_mod = load_module("ui/time")

    local function get_now_s()
        if type(time_mod) == "table"
            and type(time_mod.now) == "function"
            and type(time_mod.to_s) == "function" then
            local ok, sec = pcall(function() return time_mod.to_s(time_mod.now()) end)
            if ok and type(sec) == "number" then
                return sec
            end
        end
        return os.time()
    end

    local powerd_cache = {
        capacity = { ts = nil, val = nil },
        charging = { ts = nil, val = nil },
        charged  = { ts = nil, val = nil },
    }

    local function invalidate_powerd_cache()
        powerd_cache.capacity.ts = nil
        powerd_cache.charging.ts = nil
        powerd_cache.charged.ts = nil
    end

    local function wrap_cached_hw(target, method_name, cache_key)
        local orig = rawget(target, method_name)
        if type(orig) ~= "function" then return end
        target[method_name] = function(self, ...)
            local entry = powerd_cache[cache_key]
            local now = get_now_s()
            if entry.ts ~= nil and now >= entry.ts and (now - entry.ts) < POWERD_CACHE_TTL_S then
                return entry.val
            end
            local val = orig(self, ...)
            if val ~= nil then
                entry.val = val
                entry.ts = now
            end
            return val
        end
    end

    local function wrap_invalidator(target, method_name, use_raw)
        if type(target) ~= "table" then return end
        local orig = use_raw and rawget(target, method_name) or target[method_name]
        if type(orig) ~= "function" then return end
        local flag = "_pw4_snappy_inv_" .. method_name
        if rawget(target, flag) then return end
        target[method_name] = function(self, ...)
            invalidate_powerd_cache()
            return orig(self, ...)
        end
        target[flag] = true
    end

    local function patch_powerd_table(tbl)
        if type(tbl) ~= "table" or rawget(tbl, "_pw4_snappy_powerd_patched") then
            return
        end
        local has_hw = type(rawget(tbl, "getCapacityHW")) == "function"
            or type(rawget(tbl, "isChargingHW")) == "function"
            or type(rawget(tbl, "isChargedHW")) == "function"
        if not has_hw then return end

        wrap_cached_hw(tbl, "getCapacityHW", "capacity")
        wrap_cached_hw(tbl, "isChargingHW", "charging")
        wrap_cached_hw(tbl, "isChargedHW", "charged")
        wrap_invalidator(tbl, "afterResume", false)
        wrap_invalidator(tbl, "onCharging", false)
        wrap_invalidator(tbl, "onNotCharging", false)
        wrap_invalidator(tbl, "onResume", false)
        wrap_invalidator(tbl, "invalidateCapacityCache", false)
        tbl._pw4_snappy_powerd_patched = true
    end

    local KindlePowerD = load_module("device/kindle/powerd")
    patch_powerd_table(KindlePowerD)
    patch_powerd_table(Device.powerd)

    -- Invalidate immediately on Device power lifecycle hooks.
    wrap_invalidator(Device, "_beforeCharging", false)
    wrap_invalidator(Device, "_afterNotCharging", false)
    wrap_invalidator(Device, "_afterResume", false)
    wrap_invalidator(Device, "outofScreenSaver", false)
    wrap_invalidator(Device, "onPowerEvent", false)
    wrap_invalidator(Device, "onCharging", true)
    wrap_invalidator(Device, "onNotCharging", true)
    wrap_invalidator(Device, "onResume", true)

    -- Also invalidate on broadcast Charging / NotCharging / Resume events.
    local UIManager = load_module("ui/uimanager")
    if type(UIManager) == "table" and type(UIManager.broadcastEvent) == "function"
        and not UIManager._pw4_snappy_power_bcast_patched then
        local orig_bcast = UIManager.broadcastEvent
        UIManager.broadcastEvent = function(self, event, ...)
            if type(event) == "table" then
                local name = event.name or event.handler
                if name == "Charging" or name == "NotCharging" or name == "Resume"
                    or name == "onCharging" or name == "onNotCharging" or name == "onResume" then
                    invalidate_powerd_cache()
                end
            end
            return orig_bcast(self, event, ...)
        end
        UIManager._pw4_snappy_power_bcast_patched = true
    end
end)

-- =========================================================================
-- 5. Memoize FileChooser:getMenuItemMandatory folder counts by path:mtime
-- =========================================================================

pcall(function()
    local FileChooser = load_module("ui/widget/filechooser")
    if type(FileChooser) ~= "table"
        or type(FileChooser.getMenuItemMandatory) ~= "function" then
        return
    end
    if FileChooser._pw4_snappy_dir_cache_patched then return end

    local FileManagerShortcuts = load_module("apps/filemanager/filemanagershortcuts")

    local DIR_CACHE_MAX = 512
    local dir_cache = {}
    local dir_cache_order = {}
    local dir_cache_head = 1
    local dir_cache_tail = 0
    local dir_cache_count = 0

    local function dir_cache_put(key, val, flags)
        local existing = dir_cache[key]
        if existing then
            existing.val = val
            existing.flags = flags
            return
        end
        if dir_cache_count >= DIR_CACHE_MAX then
            local oldest = dir_cache_order[dir_cache_head]
            dir_cache_order[dir_cache_head] = nil
            dir_cache_head = dir_cache_head + 1
            if oldest ~= nil and dir_cache[oldest] ~= nil then
                dir_cache[oldest] = nil
                dir_cache_count = dir_cache_count - 1
            end
        end
        dir_cache_tail = dir_cache_tail + 1
        dir_cache_order[dir_cache_tail] = key
        dir_cache[key] = { val = val, flags = flags }
        dir_cache_count = dir_cache_count + 1
    end

    local orig_get_mandatory = FileChooser.getMenuItemMandatory
    FileChooser.getMenuItemMandatory = function(self, item, collate, ...)
        if collate == nil and type(item) == "table" and type(item.path) == "string" then
            local is_dir = (type(item.attr) == "table" and item.attr.mode == "directory")
                or item.is_file == false
            local mtime = type(item.attr) == "table" and item.attr.modification or nil
            if is_dir and mtime ~= nil then
                -- Skip cache if a book-status filter is active (book statuses can change
                -- without updating the containing directory's mtime).
                local show_filter = self.show_filter or FileChooser.show_filter
                local status_filter = type(show_filter) == "table" and show_filter.status
                if type(status_filter) ~= "table" or next(status_filter) == nil then
                    local has_shortcut = false
                    if type(FileManagerShortcuts) == "table"
                        and type(FileManagerShortcuts.hasFolderShortcut) == "function" then
                        local ok, res = pcall(FileManagerShortcuts.hasFolderShortcut, FileManagerShortcuts, item.path)
                        if ok and res then has_shortcut = true end
                    end
                    local key = item.path .. ":" .. tostring(mtime)
                    local show_hidden = FileChooser.show_hidden or self.show_hidden
                    local flags = (show_hidden and "H" or "")
                        .. (self.show_unsupported and "U" or "")
                        .. (has_shortcut and "S" or "")
                        .. ":" .. tostring(self.file_filter)
                    local cached = dir_cache[key]
                    if cached and cached.flags == flags then
                        return cached.val
                    end
                    local result = orig_get_mandatory(self, item, collate, ...)
                    if type(result) == "string" then
                        dir_cache_put(key, result, flags)
                    end
                    return result
                end
            end
        end
        return orig_get_mandatory(self, item, collate, ...)
    end
    FileChooser._pw4_snappy_dir_cache_patched = true
end)

log_info("PW4 snappy UI patch loaded")
