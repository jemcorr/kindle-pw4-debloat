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
  turbo    - A2 on non-dithered partial/UI/flashui/fast updates (rapid skimming / UI);
             full and dithered updates stay on stock waveforms.
             A clean GC16 full refresh is ensured every DFULL_REFRESH_COUNT pages,
             and UI refreshes fall through to stock GL16/GLR16 every 16 updates.

Optional companion toggle forces EPDC temperature_override to 34 C (bin 11),
then restores 4096 (ambient) on suspend and exit.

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

-- Keep clean GC16 full refreshes at least this often in fast/turbo modes.
local DFULL_REFRESH_COUNT = 18
-- Fall through to stock refreshUIImp every N DU/A2 UI updates to prevent ghosting.
local UI_DU_CLEAN_EVERY = 16

local TEMP_AMBIENT = 4096
local TEMP_BIN11 = 34
local TEMP_PATH = "/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc/temperature_override"

-- Fallback Rex waveform IDs (only used if Screen fields are missing).
local WF_FALLBACK = {
    fast = 1,      -- WAVEFORM_MODE_DU
    a2 = 6,        -- WAVEFORM_MODE_ZELDA_A2
    full = 2,      -- WAVEFORM_MODE_GC16
}

local VALID_MODES = {
    balanced = true,
    fast = true,
    turbo = true,
}

local current_mode = "balanced"
local temp_override_enabled = false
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

local function apply_temp_if_enabled()
    if temp_override_enabled then
        pcall(write_sysfs, TEMP_PATH, TEMP_BIN11)
    end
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

local function set_temp_override(enabled)
    temp_override_enabled = enabled == true
    settings_set("pw4_speed_temp_override", temp_override_enabled)
    if temp_override_enabled then
        apply_temp_if_enabled()
    else
        restore_temp_ambient()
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
local orig_fast_imp = Screen.refreshFastImp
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
            local wf
            if current_mode == "fast" then
                wf = waveform(self, "waveform_fast", WF_FALLBACK.fast)
            else
                wf = waveform(self, "waveform_a2", WF_FALLBACK.a2)
            end
            return send_refresh(self, false, wf, x, y, w, h, dither)
        end)
        if ok and did == true then return end
        return orig_partial_imp(self, x, y, w, h, dither)
    end
end

if type(orig_ui_imp) == "function" then
    Screen.refreshUIImp = function(self, x, y, w, h, dither)
        if (current_mode == "fast" or current_mode == "turbo") and not dither then
            local next_count = ui_du_count + 1
            if UI_DU_CLEAN_EVERY > 0 and next_count >= UI_DU_CLEAN_EVERY then
                ui_du_count = 0
                return orig_ui_imp(self, x, y, w, h, dither)
            end
            local ok, did = pcall(function()
                local wf
                if current_mode == "fast" then
                    wf = waveform(self, "waveform_fast", WF_FALLBACK.fast)
                else
                    wf = waveform(self, "waveform_a2", WF_FALLBACK.a2)
                end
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
        if (current_mode == "fast" or current_mode == "turbo") and not dither then
            if type(self.refreshUIImp) == "function" then
                return self:refreshUIImp(x, y, w, h, dither)
            end
        end
        return orig_flash_ui_imp(self, x, y, w, h, dither)
    end
end

if type(orig_fast_imp) == "function" then
    Screen.refreshFastImp = function(self, x, y, w, h, dither)
        if current_mode == "turbo" and not dither then
            local ok, did = pcall(function()
                local wf = waveform(self, "waveform_a2", WF_FALLBACK.a2)
                return send_refresh(self, false, wf, x, y, w, h, dither)
            end)
            if ok and did == true then return end
        end
        return orig_fast_imp(self, x, y, w, h, dither)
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
                separator = true,
                callback = function(touchmenu_instance)
                    toggle_persist_on_boot(not is_persist_on_boot())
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
            {
                text = _("Refresh: Turbo (A2, skimming/UI)"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                checked_func = function() return current_mode == "turbo" end,
                callback = function(touchmenu_instance)
                    pcall(set_mode, "turbo")
                    update_menu(touchmenu_instance)
                end,
            },
            {
                text = _("EPDC temperature override (34 C, bin 11)"),
                keep_menu_open = true,
                check_callback_updates_menu = true,
                checked_func = function() return temp_override_enabled end,
                help_text = _("Forces EPDC temperature_override to 34 C (bin 11) for stock waveform speedup. Restores 4096 (ambient) on suspend and exit."),
                callback = function(touchmenu_instance)
                    pcall(set_temp_override, not temp_override_enabled)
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

-- Device lifecycle hooks: always restore 4096 on suspend/exit, reapply 34 C on resume.

local function install_device_hooks()
    local orig_into = Device.intoScreenSaver
    if type(orig_into) == "function" then
        Device.intoScreenSaver = function(self, ...)
            restore_temp_ambient()
            local ok, err = pcall(orig_into, self, ...)
            if not ok then error(err) end
        end
    end

    local orig_out = Device.outofScreenSaver
    if type(orig_out) == "function" then
        Device.outofScreenSaver = function(self, ...)
            local ok, err = pcall(orig_out, self, ...)
            apply_temp_if_enabled()
            if not ok then error(err) end
        end
    end

    local orig_exit = Device.exit
    if type(orig_exit) == "function" then
        Device.exit = function(self, ...)
            restore_temp_ambient()
            local ok, err = pcall(orig_exit, self, ...)
            if not ok then error(err) end
        end
    end
end

-- Restore saved state on startup.

local saved_mode = settings_get("pw4_speed_mode", "balanced")
if type(saved_mode) == "string" and VALID_MODES[saved_mode] then
    current_mode = saved_mode
end
temp_override_enabled = settings_get("pw4_speed_temp_override", false) == true

if current_mode ~= "balanced" then
    enable_fast_cadence()
end
apply_temp_if_enabled()
pcall(install_device_hooks)

log_info("PW4 speed patch loaded: mode=" .. tostring(current_mode)
    .. " temp_override=" .. tostring(temp_override_enabled))
