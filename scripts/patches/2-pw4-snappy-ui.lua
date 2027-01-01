--[[--
PW4 Snappy UI Patch (KOReader v2026.03 / v2026.07.2 user patch, Kindle PaperWhite 4 / Rex)

Install to: /mnt/us/koreader/patches/2-pw4-snappy-ui.lua

Disable without deleting by setting `pw4_snappy_ui = false` in settings.reader.lua.
Disable EPDC touch-down pre-warm alone with `pw4_epdc_prewarm = false`.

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
  6. Touch-down EPDC pre-warm (EPDC_FLAG_TEST_COLLISION):
     - Hooks GestureDetector:feedEvent on contact-down (id >= 0 on a new/lifted
       slot), strictly rate-limited to >= 1.5 s after last refresh and last
       pre-warm, submitting an 8x8 dry-run MXCFB_SEND_UPDATE_REX ioctl via a
       dedicated struct mxcfb_update_data_rex (update_marker = 0) so EPDC
       powerup runs asynchronously during the tap before finger lift.
  7. Idle LuaJIT GC step:
     - Raises collectgarbage("setpause", 250) once on load and schedules a
       debounced 1.5 s post-refresh idle collectgarbage("step", 20) while
       reading (never during rapid tapping or active contact).
  8. Single-redraw instant wake (Kindle:outofScreenSaver):
     - When cvm is stopped (--framework_stop), skips the redundant nextTick
       full-screen flash in Kindle:outofScreenSaver.
  9. Faster Book <-> FileManager transitions (ReaderUI):
     - ReaderUI:showReaderCoroutine -> skips the synchronous "Opening file..."
       InfoMessage + UIManager:forceRePaint() before nextTick(doShowReader)
       while keeping all loading/password error dialogs intact.
     - ReaderUI:onHome -> suppresses the redundant "full" GC16 close refresh
       from onClose() right before FileManager:showFiles() paints.
 10. Faster single-flash sleep (Screensaver:show):
     - For image screensavers (custom wallpapers / covers), skips the redundant
       pre-flash Screen:refreshFull() so UIManager:show(screensaver_widget, "full")
       renders the dithered wallpaper in one clean GC16 flash.
 11. Snappier Wi-Fi off toggle (NetworkMgr:turnOffWifi):
     - Replaces the blind 2 s UIManager:scheduleIn delay after kindleEnableWifi(0)
       with a non-blocking 0.15 s sysfs isWifiOn() poll capped at the original
       2 s ceiling.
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
local time_mod = load_module("ui/time")

local function read_time_s()
    return time_mod.to_s(time_mod.now())
end

local function get_now_s()
    if type(time_mod) == "table"
        and type(time_mod.now) == "function"
        and type(time_mod.to_s) == "function" then
        local ok, sec = pcall(read_time_s)
        if ok and type(sec) == "number" then
            return sec
        end
    end
    return os.time()
end

local function is_valid_rect(r)
    return type(r) == "table"
        and type(r.w) == "number" and r.w > 0
        and type(r.h) == "number" and r.h > 0
end

local function restore_field(tbl, key, had_own, orig_val)
    if had_own then
        tbl[key] = orig_val
    else
        tbl[key] = nil
    end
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

-- =========================================================================
-- 6. Touch-down EPDC pre-warm (EPDC_FLAG_TEST_COLLISION)
-- =========================================================================

pcall(function()
    local PREWARM_MIN_INTERVAL_S = 1.5

    local function is_prewarm_enabled()
        if not G_reader_settings then
            return true
        end
        if type(G_reader_settings.nilOrTrue) == "function" then
            local ok, val = pcall(G_reader_settings.nilOrTrue, G_reader_settings, "pw4_epdc_prewarm")
            if ok then return val == true end
            return false
        end
        if type(G_reader_settings.isFalse) == "function" then
            local ok, val = pcall(G_reader_settings.isFalse, G_reader_settings, "pw4_epdc_prewarm")
            if ok then return not val end
            return false
        end
        return true
    end

    if not is_prewarm_enabled() then
        return
    end

    local Screen = Device.screen
    if type(Screen) ~= "table" then
        return
    end
    -- On KOReader v2026.03 PW4, Device.screen IS the framebuffer_mxcfb instance
    -- (Screen.fd / Screen.update_data); also support a nested Screen.fb table.
    local fb = type(Screen.fb) == "table" and Screen.fb or Screen
    if type(fb.fd) ~= "number" or fb.fd < 0 then
        return
    end

    local ffi = load_module("ffi")
    if type(ffi) ~= "table" or ffi.C == nil then
        return
    end
    local C = ffi.C
    load_module("ffi/posix_h")
    load_module("ffi/mxcfb_kindle_h")

    local function get_c_const(name, fallback)
        local ok, val = pcall(function() return C[name] end)
        if ok and (type(val) == "number" or type(val) == "cdata") then
            return val
        end
        return fallback
    end

    local ioctl_cmd = get_c_const("MXCFB_SEND_UPDATE_REX", nil)
    if ioctl_cmd == nil then
        return
    end

    local ok_ioctl, ioctl_sym = pcall(function() return C.ioctl end)
    if not ok_ioctl or ioctl_sym == nil then
        return
    end

    local flag_test_collision = get_c_const("EPDC_FLAG_TEST_COLLISION", 0x200)
    local update_mode_partial = get_c_const("UPDATE_MODE_PARTIAL", 0)
    local waveform_du = get_c_const("WAVEFORM_MODE_DU", 1)
    local waveform_gc16 = get_c_const("WAVEFORM_MODE_GC16", 2)
    local temp_ambient = get_c_const("TEMP_USE_AMBIENT", 0x1000)
    local dither_passthrough = get_c_const("EPDC_FLAG_USE_DITHERING_PASSTHROUGH", 0)

    -- Dedicated FFI struct allocated once; never touches fb.update_data or fb.marker.
    local ok_struct, prewarm_update_data = pcall(ffi.new, "struct mxcfb_update_data_rex")
    if not ok_struct or prewarm_update_data == nil then
        return
    end
    prewarm_update_data.update_region.top = 0
    prewarm_update_data.update_region.left = 0
    prewarm_update_data.update_region.width = 8
    prewarm_update_data.update_region.height = 8
    prewarm_update_data.waveform_mode = waveform_du
    prewarm_update_data.update_mode = update_mode_partial
    prewarm_update_data.update_marker = 0
    prewarm_update_data.temp = temp_ambient
    prewarm_update_data.flags = flag_test_collision
    pcall(function()
        prewarm_update_data.dither_mode = dither_passthrough
        prewarm_update_data.quant_bit = 0
        prewarm_update_data.hist_bw_waveform_mode = waveform_du
        prewarm_update_data.hist_gray_waveform_mode = waveform_gc16
    end)

    local prewarm_disabled = false
    local last_refresh_ts = nil
    local last_prewarm_ts = nil

    local function mark_refresh_now()
        last_refresh_ts = get_now_s()
    end

    local function wrap_mech_refresh(target)
        if type(target) ~= "table"
            or type(target.mech_refresh) ~= "function"
            or rawget(target, "_pw4_snappy_prewarm_refresh_patched") then
            return
        end
        local orig_mech_refresh = target.mech_refresh
        target.mech_refresh = function(self, ...)
            local ok, r1, r2, r3 = pcall(orig_mech_refresh, self, ...)
            pcall(mark_refresh_now)
            if not ok then error(r1, 0) end
            return r1, r2, r3
        end
        target._pw4_snappy_prewarm_refresh_patched = true
    end

    local function invoke_prewarm_ioctl()
        local fd = fb.fd
        if type(fd) ~= "number" or fd < 0 then
            return -1
        end
        return C.ioctl(fd, ioctl_cmd, prewarm_update_data)
    end

    local function maybe_prewarm_epdc()
        if prewarm_disabled then return end
        local now = get_now_s()
        if last_refresh_ts ~= nil then
            if now < last_refresh_ts then
                last_refresh_ts = now
                return
            end
            if (now - last_refresh_ts) < PREWARM_MIN_INTERVAL_S then
                return
            end
        end
        if last_prewarm_ts ~= nil then
            if now < last_prewarm_ts then
                last_prewarm_ts = now
                return
            end
            if (now - last_prewarm_ts) < PREWARM_MIN_INTERVAL_S then
                return
            end
        end
        if not is_prewarm_enabled() then
            return
        end
        last_prewarm_ts = now
        local ok, ret = pcall(invoke_prewarm_ioctl)
        if not ok or type(ret) ~= "number" or ret < 0 then
            prewarm_disabled = true
            log_info("PW4 EPDC pre-warm disabled after failure:", tostring(ret))
        end
    end

    local function has_contact_down(gd, tevs)
        if type(tevs) ~= "table" then return false end
        local active = type(gd) == "table" and type(gd.active_contacts) == "table"
            and gd.active_contacts or nil
        for i = 1, #tevs do
            local tev = tevs[i]
            if type(tev) == "table" and type(tev.id) == "number" and tev.id >= 0 then
                local contact = active and tev.slot ~= nil and active[tev.slot] or nil
                if not contact or contact.down == false then
                    return true
                end
            end
        end
        return false
    end

    local function wrap_feed_event(target, use_raw)
        if type(target) ~= "table" then
            return false
        end
        if rawget(target, "_pw4_snappy_prewarm_patched") then
            return true
        end
        local orig_feed_event = use_raw and rawget(target, "feedEvent") or target.feedEvent
        if type(orig_feed_event) ~= "function" then
            return false
        end
        target.feedEvent = function(self, tevs, ...)
            if not prewarm_disabled and has_contact_down(self, tevs) then
                pcall(maybe_prewarm_epdc)
            end
            return orig_feed_event(self, tevs, ...)
        end
        target._pw4_snappy_prewarm_patched = true
        return true
    end

    local GestureDetector = load_module("device/gesturedetector")
    local gd_patched = wrap_feed_event(GestureDetector, true)
    if type(Device.input) == "table" and type(Device.input.gesture_detector) == "table" then
        local gd = Device.input.gesture_detector
        if type(rawget(gd, "feedEvent")) == "function" or not gd_patched then
            if wrap_feed_event(gd, false) then
                gd_patched = true
            end
        end
    end

    if gd_patched then
        wrap_mech_refresh(Screen)
        if fb ~= Screen then
            wrap_mech_refresh(fb)
        end
    end
end)

-- =========================================================================
-- 7. Idle LuaJIT GC step (cuts p95/p99 page-turn jitter)
-- =========================================================================

pcall(function()
    local IDLE_GC_PAUSE = 250
    local IDLE_GC_DELAY_S = 1.5
    local IDLE_GC_STEP_KB = 20

    if not Device._pw4_snappy_gc_pause_set then
        pcall(collectgarbage, "setpause", IDLE_GC_PAUSE)
        Device._pw4_snappy_gc_pause_set = true
    end

    local function has_active_touch()
        local input = Device.input
        local gd = type(input) == "table" and input.gesture_detector or nil
        return type(gd) == "table" and type(gd.contact_count) == "number" and gd.contact_count > 0
    end

    local idle_gc_cb
    local function schedule_idle_gc()
        local UIManager = load_module("ui/uimanager")
        if type(UIManager) ~= "table"
            or type(UIManager.scheduleIn) ~= "function" then
            return
        end
        if type(UIManager.unschedule) == "function" then
            pcall(UIManager.unschedule, UIManager, idle_gc_cb)
        end
        pcall(UIManager.scheduleIn, UIManager, IDLE_GC_DELAY_S, idle_gc_cb)
    end

    idle_gc_cb = function()
        if Device.screen_saver_mode then
            return
        end
        if has_active_touch() then
            schedule_idle_gc()
            return
        end
        pcall(collectgarbage, "step", IDLE_GC_STEP_KB)
    end

    local function wrap_gc_mech_refresh(target)
        if type(target) ~= "table" or type(target.mech_refresh) ~= "function" then
            return false
        end
        if rawget(target, "_pw4_snappy_idle_gc_patched") then
            return true
        end
        local orig_mech_refresh = target.mech_refresh
        target.mech_refresh = function(self, ...)
            local ok, r1, r2, r3 = pcall(orig_mech_refresh, self, ...)
            if ok then
                pcall(schedule_idle_gc)
                return r1, r2, r3
            end
            error(r1, 0)
        end
        target._pw4_snappy_idle_gc_patched = true
        return true
    end

    local Screen = Device.screen
    local hooked = wrap_gc_mech_refresh(Screen)
    if not hooked and type(Screen) == "table" and type(Screen.fb) == "table" then
        hooked = wrap_gc_mech_refresh(Screen.fb)
    end

    if not hooked then
        local UIManager = load_module("ui/uimanager")
        if type(UIManager) == "table"
            and type(UIManager._refresh) == "function"
            and not UIManager._pw4_snappy_idle_gc_patched then
            local orig_refresh = UIManager._refresh
            UIManager._refresh = function(self, mode, ...)
                local ok, r1, r2, r3 = pcall(orig_refresh, self, mode, ...)
                if ok then
                    if mode ~= nil then
                        pcall(schedule_idle_gc)
                    end
                    return r1, r2, r3
                end
                error(r1, 0)
            end
            UIManager._pw4_snappy_idle_gc_patched = true
        end
    end
end)

-- 8. Single-Redraw Instant Wake (skip redundant second full-screen flash)
-- Under --framework_stop, Amazon's cvm framework is not running, so the extra
-- UIManager:nextTick(setDirty("all", "full")) in Kindle:outofScreenSaver
-- (device.lua:786) only adds a redundant ~477 ms GC16 flash on every wake.
pcall(function()
    if type(Device.outofScreenSaver) ~= "function"
        or rawget(Device, "_pw4_snappy_wake_patched") then
        return
    end
    local UIManager = load_module("ui/uimanager")
    if type(UIManager) ~= "table" or type(UIManager.nextTick) ~= "function" then
        return
    end

    -- Check once at startup whether Amazon's cvm framework is stopped (zero fork on wake).
    local framework_stopped = false
    pcall(function()
        local rc = os.execute("pidof cvm >/dev/null 2>&1")
        framework_stopped = (rc ~= 0 and rc ~= true)
    end)

    local orig_out = Device.outofScreenSaver
    Device.outofScreenSaver = function(self, ...)
        if not framework_stopped or not self.screen_saver_mode then
            return orig_out(self, ...)
        end
        local orig_next_tick = UIManager.nextTick
        local suppressed = false
        UIManager.nextTick = function(um, fn, ...)
            if not suppressed and type(fn) == "function" then
                suppressed = true
                return
            end
            return orig_next_tick(um, fn, ...)
        end
        local ok, r1, r2, r3 = pcall(orig_out, self, ...)
        UIManager.nextTick = orig_next_tick
        if not ok then
            error(r1, 0)
        end
        return r1, r2, r3
    end
    Device._pw4_snappy_wake_patched = true
end)

-- =========================================================================
-- 9. Faster Book <-> FileManager transitions (ReaderUI)
-- =========================================================================
-- Verified against KOReader v2026.07.2 frontend/apps/reader/readerui.lua:
--   - showReaderCoroutine (lines 711-737) shows a synchronous timeout=0.0
--     "Opening file..." InfoMessage (lines 712-716) and calls
--     UIManager:forceRePaint() (line 718) before scheduling doShowReader in
--     UIManager:nextTick (line 719), burning an extra EPDC refresh.
--     Restoring UIManager methods before nextTick preserves all error dialogs
--     (lines 731, 751, 914) and password prompts (line 760).
--   - onHome (lines 929-934) calls self:onClose() with full_refresh=nil, which
--     invokes UIManager:close(self.dialog, "full") (line 887) right before
--     self:showFileManager(file) paints the file browser.
pcall(function()
    local ReaderUI = load_module("apps/reader/readerui")
    if type(ReaderUI) ~= "table" then return end

    if type(ReaderUI.showReaderCoroutine) == "function"
        and not ReaderUI._pw4_snappy_show_reader_patched then
        local orig_show_reader_co = ReaderUI.showReaderCoroutine
        ReaderUI.showReaderCoroutine = function(self, file, provider, seamless, ...)
            local UIManager = load_module("ui/uimanager")
            if type(UIManager) ~= "table"
                or type(UIManager.show) ~= "function"
                or type(UIManager.forceRePaint) ~= "function" then
                return orig_show_reader_co(self, file, provider, seamless, ...)
            end

            local had_show = rawget(UIManager, "show") ~= nil
            local orig_show = UIManager.show
            local had_repaint = rawget(UIManager, "forceRePaint") ~= nil
            local orig_repaint = UIManager.forceRePaint
            local had_next_tick = rawget(UIManager, "nextTick") ~= nil
            local orig_next_tick = UIManager.nextTick
            local restored = false
            local function restore_uimgr()
                if restored then return end
                restored = true
                restore_field(UIManager, "show", had_show, orig_show)
                restore_field(UIManager, "forceRePaint", had_repaint, orig_repaint)
                if type(orig_next_tick) == "function" then
                    restore_field(UIManager, "nextTick", had_next_tick, orig_next_tick)
                end
            end

            local skipped_info = false
            local skipped_repaint = false
            UIManager.show = function(uimgr, widget, ...)
                if uimgr == UIManager and not skipped_info
                    and type(widget) == "table" and widget.timeout == 0 then
                    skipped_info = true
                    return
                end
                return orig_show(uimgr, widget, ...)
            end
            UIManager.forceRePaint = function(uimgr, ...)
                if uimgr == UIManager and not skipped_repaint then
                    skipped_repaint = true
                    return
                end
                return orig_repaint(uimgr, ...)
            end
            if type(orig_next_tick) == "function" then
                UIManager.nextTick = function(uimgr, ...)
                    restore_uimgr()
                    return orig_next_tick(uimgr, ...)
                end
            end

            local ok, r1, r2 = pcall(orig_show_reader_co, self, file, provider, seamless, ...)
            restore_uimgr()
            if not ok then error(r1) end
            return r1, r2
        end
        ReaderUI._pw4_snappy_show_reader_patched = true
    end

    if type(ReaderUI.onHome) == "function"
        and not ReaderUI._pw4_snappy_on_home_patched then
        local orig_on_home = ReaderUI.onHome
        ReaderUI.onHome = function(self, ...)
            local UIManager = load_module("ui/uimanager")
            if type(UIManager) ~= "table" or type(UIManager.close) ~= "function" then
                return orig_on_home(self, ...)
            end

            local target_dialog = self.dialog or self
            local had_close = rawget(UIManager, "close") ~= nil
            local orig_close = UIManager.close
            local had_on_close = rawget(self, "onClose") ~= nil
            local orig_self_on_close = self.onClose
            local on_close_restored = false
            local uimgr_close_restored = false

            local function restore_self_on_close()
                if not on_close_restored then
                    on_close_restored = true
                    restore_field(self, "onClose", had_on_close, orig_self_on_close)
                end
            end
            local function restore_uimgr_close()
                if not uimgr_close_restored then
                    uimgr_close_restored = true
                    restore_field(UIManager, "close", had_close, orig_close)
                end
            end

            if type(orig_self_on_close) == "function" then
                self.onClose = function(s, full_refresh, ...)
                    if s == self and full_refresh == nil then
                        full_refresh = false
                    end
                    restore_self_on_close()
                    return orig_self_on_close(s, full_refresh, ...)
                end
            end
            UIManager.close = function(uimgr, widget, refreshtype, ...)
                if uimgr == UIManager and widget == target_dialog then
                    restore_uimgr_close()
                    if refreshtype == "full" then
                        return orig_close(uimgr, widget, false, ...)
                    end
                end
                return orig_close(uimgr, widget, refreshtype, ...)
            end

            local ok, r1, r2 = pcall(orig_on_home, self, ...)
            restore_self_on_close()
            restore_uimgr_close()
            if not ok then error(r1) end
            return r1, r2
        end
        ReaderUI._pw4_snappy_on_home_patched = true
    end
end)

-- =========================================================================
-- 10. Faster single-flash Sleep (Screensaver:show)
-- =========================================================================
-- Verified against KOReader v2026.07.2 frontend/ui/screensaver.lua:
--   - In Screensaver:show() (lines 488-492), image screensavers ("cover" and
--     "random_image", including /mnt/us/wallpapers/out) call
--     Screen:refreshFull(0, 0, screen_w, screen_h) to pre-flash white before
--     UIManager:show(self.screensaver_widget, "full") (line 669) runs a second
--     full dithered GC16 flash. Keep Screen:clear() (RAM fill, line 490) and
--     skip only the redundant line 492 pre-flash.
pcall(function()
    local Screensaver = load_module("ui/screensaver")
    if type(Screensaver) ~= "table"
        or type(Screensaver.show) ~= "function"
        or Screensaver._pw4_snappy_sleep_patched then
        return
    end

    local orig_ss_show = Screensaver.show
    Screensaver.show = function(self, ...)
        local Screen = Device.screen
        local is_image = type(self.modeIsImage) == "function" and self:modeIsImage()
        local is_eink = type(Device.hasEinkScreen) ~= "function" or Device:hasEinkScreen()
        if not is_image or not is_eink or type(Screen) ~= "table"
            or type(Screen.refreshFull) ~= "function" then
            return orig_ss_show(self, ...)
        end

        local had_refresh_full = rawget(Screen, "refreshFull") ~= nil
        local orig_refresh_full = Screen.refreshFull
        local restored = false
        local function restore_refresh_full()
            if not restored then
                restored = true
                restore_field(Screen, "refreshFull", had_refresh_full, orig_refresh_full)
            end
        end

        Screen.refreshFull = function(scr, ...)
            if scr == Screen then
                restore_refresh_full()
                return
            end
            return orig_refresh_full(scr, ...)
        end

        local ok, r1, r2 = pcall(orig_ss_show, self, ...)
        restore_refresh_full()
        if not ok then error(r1) end
        return r1, r2
    end
    Screensaver._pw4_snappy_sleep_patched = true
end)

-- =========================================================================
-- 11. Snappier Wi-Fi off toggle (Device / NetworkMgr:turnOffWifi)
-- =========================================================================
-- Verified against KOReader v2026.07.2 frontend/device/kindle/device.lua:
--   - Kindle:initNetworkManager defines NetworkMgr:turnOffWifi (lines 441-447)
--     with a blind UIManager:scheduleIn(2, complete_callback) delay (line 445)
--     after async LIPC kindleEnableWifi(0).
--   - NetworkMgr.isWifiOn uses sysfsWifiOn (/sys/class/net/wlan0, device.lua:523
--     / network/manager.lua:206-209). Poll isWifiOn() non-blockingly every
--     0.15 s up to the original 2 s cap so complete_callback (TouchMenu
--     updateItems + NetworkDisconnected) runs as soon as wlan0 tears down.
pcall(function()
    local WIFI_OFF_POLL_S = 0.15

    local function patch_network_mgr(nm)
        if type(nm) ~= "table"
            or type(nm.turnOffWifi) ~= "function"
            or rawget(nm, "_pw4_snappy_wifi_off_patched") then
            return
        end

        local orig_turn_off = nm.turnOffWifi
        nm.turnOffWifi = function(self, complete_callback, ...)
            if type(complete_callback) ~= "function"
                or type(self.isWifiOn) ~= "function" then
                return orig_turn_off(self, complete_callback, ...)
            end

            local UIManager = load_module("ui/uimanager")
            if type(UIManager) ~= "table"
                or type(UIManager.scheduleIn) ~= "function" then
                return orig_turn_off(self, complete_callback, ...)
            end

            local had_sched = rawget(UIManager, "scheduleIn") ~= nil
            local orig_sched = UIManager.scheduleIn
            local intercepted_delay = nil

            UIManager.scheduleIn = function(uimgr, delay, cb, ...)
                if uimgr == UIManager and intercepted_delay == nil
                    and type(delay) == "number" and delay > 0.5
                    and cb == complete_callback then
                    intercepted_delay = delay
                    return
                end
                return orig_sched(uimgr, delay, cb, ...)
            end

            local ok, r1, r2 = pcall(orig_turn_off, self, complete_callback, ...)
            restore_field(UIManager, "scheduleIn", had_sched, orig_sched)
            if not ok then error(r1) end

            if intercepted_delay ~= nil then
                local max_delay = intercepted_delay
                local max_polls = math.max(1, math.ceil(max_delay / WIFI_OFF_POLL_S) + 2)
                local elapsed = 0
                local polls = 0

                local function poll_wifi_off()
                    polls = polls + 1
                    local ok_check, wifi_on = pcall(self.isWifiOn, self)
                    if (ok_check and not wifi_on)
                        or elapsed >= (max_delay - 1e-6)
                        or polls >= max_polls then
                        complete_callback()
                        return
                    end
                    local step = math.min(WIFI_OFF_POLL_S, max_delay - elapsed)
                    if step <= 1e-6 then
                        complete_callback()
                        return
                    end
                    elapsed = elapsed + step
                    local ok_resched = pcall(UIManager.scheduleIn, UIManager, step, poll_wifi_off)
                    if not ok_resched then
                        complete_callback()
                    end
                end

                local first_step = math.min(WIFI_OFF_POLL_S, max_delay)
                elapsed = first_step
                local ok_first = pcall(UIManager.scheduleIn, UIManager, first_step, poll_wifi_off)
                if not ok_first then
                    complete_callback()
                end
            end

            return r1, r2
        end
        nm._pw4_snappy_wifi_off_patched = true
    end

    -- Wrap Device:initNetworkManager in case NetworkMgr is initialized after this patch.
    if type(Device.initNetworkManager) == "function"
        and not rawget(Device, "_pw4_snappy_init_nm_patched") then
        local orig_init_nm = Device.initNetworkManager
        Device.initNetworkManager = function(self, nm, ...)
            local ok, r1, r2 = pcall(orig_init_nm, self, nm, ...)
            if not ok then error(r1) end
            pcall(patch_network_mgr, nm)
            return r1, r2
        end
        Device._pw4_snappy_init_nm_patched = true
    end

    -- Also patch an already-loaded NetworkMgr without triggering eager NetworkMgr:init().
    local loaded_nm = package and type(package.loaded) == "table"
        and package.loaded["ui/network/manager"] or nil
    if type(loaded_nm) == "table" then
        patch_network_mgr(loaded_nm)
    end
end)

log_info("PW4 snappy UI patch loaded")
