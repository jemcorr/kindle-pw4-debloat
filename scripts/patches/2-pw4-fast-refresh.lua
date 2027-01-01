--[[--
PW4 Speed Mode & Fast Refresh (KOReader user patch, Kindle PaperWhite 4 / Rex)

Install to: /mnt/us/koreader/patches/2-pw4-fast-refresh.lua

Measured on PW4 (amzn,imx6sll-rex, FW 5.18.1):
  Balanced (stock REAGL GLR16): ~493 ms full text update
  Fast Text (DU):               ~254 ms at ambient 28 C (bin 9)
                                ~210 ms with EPDC temp override 34 C (bin 11)
  Turbo (A2):                   ~148 ms (for skimming / rapid UI navigation)

Modes:
  balanced - stock KOReader waveform selection (GLR16 partial, GC16 full)
  fast     - DU on non-dithered partial (text) and UI/flashui updates; GC16 full
             updates and dithered/image regions stay on stock waveforms.
             A clean GC16 full refresh is ensured every DFULL_REFRESH_COUNT pages,
             and UI refreshes fall through to stock GL16/GLR16 every 16 updates.

Menu location: Settings -> Device -> PW4 Speed Mode
--]]--

local function load_module(name)
    local ok, mod = pcall(require, name)
    if ok then return mod end
    return nil
end

local Device = load_module("device")
if type(Device) ~= "table" then return end
if Device.model ~= "KindlePaperWhite4" then return end

local Screen = Device.screen
if type(Screen) ~= "table" or type(Screen.mech_refresh) ~= "function" then
    return
end

local logger = load_module("logger") or {}
local function log_info(...)
    if type(logger.info) == "function" then
        pcall(logger.info, ...)
    end
end

local gettext = load_module("gettext")
local _ = type(gettext) == "function" and gettext or function(s) return s end

-- Keep clean GC16 full refreshes at least this often in fast mode.
local DFULL_REFRESH_COUNT = 18
-- Fall through to stock refreshUIImp every N DU UI updates to prevent ghosting.
local UI_DU_CLEAN_EVERY = 16

local TEMP_AMBIENT = 4096
local TEMP_PATH = "/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc/temperature_override"

-- Fallback Rex waveform IDs (only used if Screen fields are missing).
local WF_FALLBACK = {
    fast = 1,      -- WAVEFORM_MODE_DU
    full = 2,      -- WAVEFORM_MODE_GC16
}

local VALID_MODES = {
    balanced = true,
    fast = true,
}

local current_mode = "balanced"
local partial_count = 0
local ui_du_count = 0
local saved_full_refresh_count = nil

local function settings_get(key, default)
    local ok, value = pcall(function()
        if G_reader_settings and type(G_reader_settings.readSetting) == "function" then
            return G_reader_settings:readSetting(key)
        end
    end)
    if ok and value ~= nil then return value end
    return default
end

local function settings_set(key, value)
    pcall(function()
        if G_reader_settings and type(G_reader_settings.saveSetting) == "function" then
            G_reader_settings:saveSetting(key, value)
        end
    end)
end

local function write_sysfs(path, value)
    local ok, result = pcall(function()
        local f = io.open(path, "w")
        if not f then return false end
        local wrote = f:write(tostring(value) .. "\n")
        f:close()
        return wrote ~= nil
    end)
    return ok and result == true
end

local function restore_temp_ambient()
    pcall(write_sysfs, TEMP_PATH, TEMP_AMBIENT)
end

local function request_full_refresh()
    pcall(function()
        local UIManager = load_module("ui/uimanager")
        if not UIManager then return end
        local function do_refresh()
            pcall(function()
                if type(UIManager.setDirty) == "function" then
                    UIManager:setDirty("all", "full")
                end
            end)
        end
        if type(UIManager.nextTick) == "function" then
            UIManager:nextTick(do_refresh)
        else
            do_refresh()
        end
    end)
end

local function enable_fast_cadence()
    pcall(function()
        local UIManager = load_module("ui/uimanager")
        if not UIManager then return end
        if saved_full_refresh_count == nil then
            saved_full_refresh_count = UIManager.FULL_REFRESH_COUNT
        end
        UIManager.FULL_REFRESH_COUNT = DFULL_REFRESH_COUNT
    end)
end

local function restore_fast_cadence()
    pcall(function()
        local UIManager = load_module("ui/uimanager")
        if UIManager and saved_full_refresh_count ~= nil
            and UIManager.FULL_REFRESH_COUNT == DFULL_REFRESH_COUNT then
            UIManager.FULL_REFRESH_COUNT = saved_full_refresh_count
        end
        saved_full_refresh_count = nil
    end)
end

local function set_mode(mode)
    if not VALID_MODES[mode] then return end
    current_mode = mode
    partial_count = 0
    ui_du_count = 0
    settings_set("pw4_speed_mode", mode)
    if mode == "balanced" then
        restore_fast_cadence()
    else
        enable_fast_cadence()
    end
    request_full_refresh()
end

local function waveform(screen, field, fallback)
    local ok, value = pcall(function() return screen[field] end)
    if ok and type(value) == "number" then return value end
    return fallback
end

local function send_refresh(screen, is_flashing, waveform_mode, x, y, w, h, dither)
    local ok, result = pcall(function()
        return screen:mech_refresh(is_flashing, waveform_mode, x, y, w, h, dither)
    end)
    return ok, result
end

-- Waveform hooks: wrap *Imp so explicit waveform selection stays compatible
-- with KOReader's public refresh wrappers and UIManager's cached refresh table.

local orig_partial_imp = Screen.refreshPartialImp
local orig_ui_imp = Screen.refreshUIImp
local orig_flash_ui_imp = Screen.refreshFlashUIImp
local orig_full_imp = Screen.refreshFullImp
local orig_flash_partial_imp = Screen.refreshFlashPartialImp

if type(orig_partial_imp) == "function" then
    Screen.refreshPartialImp = function(self, x, y, w, h, dither)
        if current_mode == "balanced" or dither then
            return orig_partial_imp(self, x, y, w, h, dither)
        end
        local ok, did = pcall(function()
            partial_count = partial_count + 1
            if DFULL_REFRESH_COUNT > 0 and partial_count >= DFULL_REFRESH_COUNT then
                partial_count = 0
                local full_wf = waveform(self, "waveform_full", WF_FALLBACK.full)
                if send_refresh(self, true, full_wf, x, y, w, h, dither) then
                    return true
                end
            end
            local wf = waveform(self, "waveform_fast", WF_FALLBACK.fast)
            return send_refresh(self, false, wf, x, y, w, h, dither)
        end)
        if ok and did == true then return end
        return orig_partial_imp(self, x, y, w, h, dither)
    end
end

if type(orig_ui_imp) == "function" then
    Screen.refreshUIImp = function(self, x, y, w, h, dither)
        if current_mode == "fast" and not dither then
            local next_count = ui_du_count + 1
            if UI_DU_CLEAN_EVERY > 0 and next_count >= UI_DU_CLEAN_EVERY then
                ui_du_count = 0
                return orig_ui_imp(self, x, y, w, h, dither)
            end
            local ok, did = pcall(function()
                local wf = waveform(self, "waveform_fast", WF_FALLBACK.fast)
                return send_refresh(self, false, wf, x, y, w, h, false)
            end)
            if ok and did == true then
                ui_du_count = next_count
                return
            end
        end
        return orig_ui_imp(self, x, y, w, h, dither)
    end
end

if type(orig_flash_ui_imp) == "function" then
    Screen.refreshFlashUIImp = function(self, x, y, w, h, dither)
        if current_mode == "fast" and not dither then
            if type(self.refreshUIImp) == "function" then
                return self:refreshUIImp(x, y, w, h, dither)
            end
        end
        return orig_flash_ui_imp(self, x, y, w, h, dither)
    end
end

if type(orig_full_imp) == "function" then
    Screen.refreshFullImp = function(self, x, y, w, h, dither)
        partial_count = 0
        ui_du_count = 0
        return orig_full_imp(self, x, y, w, h, dither)
    end
end

if type(orig_flash_partial_imp) == "function" then
    Screen.refreshFlashPartialImp = function(self, x, y, w, h, dither)
        partial_count = 0
        ui_du_count = 0
        return orig_flash_partial_imp(self, x, y, w, h, dither)
    end
end

-- Master hardware/OS/waveform optimization controller hooks
local HW_TUNE_SH = "/mnt/us/extensions/hw-tune/hw-tune.sh"
local PERF_ACTIVE_FLAG = "/tmp/pw4_perf_active"
local PERSIST_BOOT_FLAG = "/mnt/us/extensions/hw-tune/PERSIST_ON_BOOT"
local AUTO_LAUNCH_FLAG = "/mnt/us/extensions/hw-tune/AUTO_LAUNCH_KOREADER"
local DIRECT_BOOT_FLAG = "/mnt/us/extensions/hw-tune/DIRECT_BOOT_KOREADER"
local WFM_PROFILE_FILE = "/mnt/us/extensions/hw-tune/WFM_PROFILE"

local function file_exists(path)
    local f = io.open(path, "r")
    if f then f:close(); return true end
    return false
end

local function read_trimmed(path, default)
    local f = io.open(path, "r")
    if not f then return default end
    local s = f:read("*a")
    f:close()
    if not s then return default end
    s = (s:gsub("%s+$", ""))
    return (#s > 0) and s or default
end

local function is_perf_active()
    return file_exists(PERF_ACTIVE_FLAG)
end

local function is_persist_on_boot()
    return file_exists(PERSIST_BOOT_FLAG)
end

local function is_auto_launch_koreader()
    return file_exists(AUTO_LAUNCH_FLAG)
end

local function is_direct_boot_koreader()
    return file_exists(DIRECT_BOOT_FLAG)
end

local function get_wfm_profile()
    local p = read_trimmed(WFM_PROFILE_FILE, "ultra")
    return (p == "fast") and "fast" or "ultra"
end

local function show_toast(msg)
    pcall(function()
        local UIManager = load_module("ui/uimanager")
        local InfoMessage = load_module("ui/widget/infomessage")
        if UIManager and InfoMessage then
            UIManager:show(InfoMessage:new{ text = msg, timeout = 2 })
        end
    end)
end

local function toggle_perf_optimizations(enable)
    pcall(function()
        if enable then
            show_toast(_("Applying PW4 performance optimizations..."))
            os.execute(HW_TUNE_SH .. " active >/dev/null 2>&1")
            show_toast(_("PW4 performance optimizations ENABLED"))
        else
            show_toast(_("Reverting to stock hardware profile..."))
            os.execute(HW_TUNE_SH .. " revert >/dev/null 2>&1")
            show_toast(_("PW4 performance optimizations DISABLED"))
        end
    end)
end

local function toggle_persist_on_boot(enable)
    pcall(function()
        if enable then
            write_sysfs(PERSIST_BOOT_FLAG, "1")
        else
            os.remove(PERSIST_BOOT_FLAG)
        end
    end)
end

local function toggle_auto_launch_koreader(enable)
    pcall(function()
        if enable then
            write_sysfs(AUTO_LAUNCH_FLAG, "1")
        else
            os.remove(AUTO_LAUNCH_FLAG)
        end
    end)
end

local function toggle_direct_boot_koreader(enable)
    pcall(function()
        if enable then
            write_sysfs(DIRECT_BOOT_FLAG, "1")
        else
            os.remove(DIRECT_BOOT_FLAG)
        end
    end)
end

local function set_wfm_profile(profile)
    pcall(function()
        write_sysfs(WFM_PROFILE_FILE, profile)
        if is_perf_active() then
            os.execute(HW_TUNE_SH .. " active >/dev/null 2>&1")
        end
    end)
end

-- Menu integration: Settings -> Device -> PW4 Speed Mode

local function make_speed_menu_item()
    local function update_menu(touchmenu_instance)
        if touchmenu_instance and type(touchmenu_instance.updateItems) == "function" then
            pcall(function() touchmenu_instance:updateItems() end)
        end
    end

    return {
        text = _("PW4 Speed Mode"),
        sorting_hint = "device",
        sub_item_table = {
            {
                text = _("Enable performance optimizations"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                checked_func = is_perf_active,
                help_text = _("Toggles all PW4 upgrades live: eMMC noop/128KB, VM tunables, Ring-0 touch boost (kindle_input_boost.ko), RAM custom DC-balanced waveform, and EPDC keep-warm."),
                callback = function(touchmenu_instance)
                    toggle_perf_optimizations(not is_perf_active())
                    update_menu(touchmenu_instance)
                end,
            },
            {
                text = _("  Persist on boot"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                enabled_func = is_perf_active,
                checked_func = is_persist_on_boot,
                help_text = _("Automatically re-enables all PW4 performance optimizations on every boot (via /mnt/us/extensions/hw-tune/PERSIST_ON_BOOT). Uncheck to boot stock."),
                callback = function(touchmenu_instance)
                    toggle_persist_on_boot(not is_persist_on_boot())
                    update_menu(touchmenu_instance)
                end,
            },
            {
                text = _("  Auto-launch KOReader on boot"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                checked_func = is_auto_launch_koreader,
                help_text = _("Automatically launches KOReader after stock boot finishes. Exiting KOReader still returns to Kindle Home."),
                callback = function(touchmenu_instance)
                    toggle_auto_launch_koreader(not is_auto_launch_koreader())
                    update_menu(touchmenu_instance)
                end,
            },
            {
                text = _("  Direct-boot KOReader (25s, skip Java UI)"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                checked_func = is_direct_boot_koreader,
                help_text = _("Bypasses Amazon's 45s Java UI on boot and launches KOReader directly (~25s cold boot). Exiting KOReader still loads Kindle Home. Drop /mnt/us/DISABLE_DIRECT_BOOT over USB to bypass."),
                separator = true,
                callback = function(touchmenu_instance)
                    toggle_direct_boot_koreader(not is_direct_boot_koreader())
                    update_menu(touchmenu_instance)
                end,
            },
            {
                text = _("Waveform: Ultra (265ms GL16 / 171ms DU)"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                enabled_func = is_perf_active,
                checked_func = function() return get_wfm_profile() == "ultra" end,
                callback = function(touchmenu_instance)
                    set_wfm_profile("ultra")
                    update_menu(touchmenu_instance)
                end,
            },
            {
                text = _("Waveform: Fast (336ms GL16 / 183ms DU)"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                enabled_func = is_perf_active,
                checked_func = function() return get_wfm_profile() == "fast" end,
                separator = true,
                callback = function(touchmenu_instance)
                    set_wfm_profile("fast")
                    update_menu(touchmenu_instance)
                end,
            },
            {
                text = _("Refresh: Balanced (16-gray GL16/GLR16)"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                checked_func = function() return current_mode == "balanced" end,
                callback = function(touchmenu_instance)
                    pcall(set_mode, "balanced")
                    update_menu(touchmenu_instance)
                end,
            },
            {
                text = _("Refresh: Fast Text (1-bit DU)"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                checked_func = function() return current_mode == "fast" end,
                callback = function(touchmenu_instance)
                    pcall(set_mode, "fast")
                    update_menu(touchmenu_instance)
                end,
            },
        },
    }
end

local function inject_menu(menu_instance)
    if type(menu_instance) ~= "table" then return end
    if type(menu_instance.menu_items) ~= "table" then return end
    menu_instance.menu_items.pw4_speed_mode = make_speed_menu_item()
end

local function patch_menu_module(module_name)
    local mod = load_module(module_name)
    if type(mod) ~= "table" then return end
    if type(mod.setUpdateItemTable) ~= "function" then return end
    if mod._pw4_speed_patched then return end
    local orig = mod.setUpdateItemTable
    mod.setUpdateItemTable = function(self, ...)
        pcall(inject_menu, self)
        return orig(self, ...)
    end
    mod._pw4_speed_patched = true
end

pcall(patch_menu_module, "apps/reader/modules/readermenu")
pcall(patch_menu_module, "apps/filemanager/filemanagermenu")

-- Restore saved state on startup (always reset EPDC temp override to ambient).

local saved_mode = settings_get("pw4_speed_mode", "balanced")
if saved_mode == "turbo" then
    saved_mode = "fast"
    settings_set("pw4_speed_mode", "fast")
end
if type(saved_mode) == "string" and VALID_MODES[saved_mode] then
    current_mode = saved_mode
end

if current_mode ~= "balanced" then
    enable_fast_cadence()
end
restore_temp_ambient()

log_info("PW4 speed patch loaded: mode=" .. tostring(current_mode))
