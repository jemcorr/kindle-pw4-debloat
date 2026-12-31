#!/usr/bin/env luajit
-- EPDC temperature_override sweep across waveform temperature bins (100% RAM-only, restores 4096)
local ffi = require("ffi")
ffi.cdef[[
typedef long time_t;
struct timespec { time_t tv_sec; long tv_nsec; };
int clock_gettime(int clk_id, struct timespec *tp);
int usleep(unsigned int usec);
int open(const char *pathname, int flags);
int close(int fd);
int ioctl(int fd, unsigned long request, ...);
void *mmap(void *addr, size_t length, int prot, int flags, int fd, long offset);
int munmap(void *addr, size_t length);
struct mxcfb_rect { uint32_t top, left, width, height; };
struct mxcfb_alt_buffer_data { uint32_t phys_addr, width, height; struct mxcfb_rect alt_update_region; };
struct mxcfb_update_data_rex {
  struct mxcfb_rect update_region;
  uint32_t waveform_mode, update_mode, update_marker;
  int temp; unsigned int flags; int dither_mode, quant_bit;
  struct mxcfb_alt_buffer_data alt_buffer_data;
  uint32_t hist_bw_waveform_mode, hist_gray_waveform_mode;
};
struct mxcfb_update_marker_data { uint32_t update_marker, collision_test; };
]]
local C = ffi.C
local MXCFB_SEND_UPDATE_REX = 1079002670
local MXCFB_WAIT_FOR_UPDATE_COMPLETE = 3221767727
local TEMP_OVR = "/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc/temperature_override"
local ts = ffi.new("struct timespec")
local function now_ms() C.clock_gettime(1, ts); return tonumber(ts.tv_sec)*1000.0 + tonumber(ts.tv_nsec)/1e6 end
local function rfile(p) local f=io.open(p,"r"); if not f then return "" end local s=f:read("*a"); f:close(); return (s:gsub("%s+$","")) end
local function wfile(p,v) local f=io.open(p,"w"); if not f then return false end f:write(v); f:close(); return true end

local fd = C.open("/dev/fb0", 2)
local stride = tonumber(rfile("/sys/class/graphics/fb0/stride")) or 1088
local fb_size = stride * 1448
local map = C.mmap(nil, fb_size, 3, 1, fd, 0)
local ptr = ffi.cast("uint8_t*", map)
local backup = ffi.new("uint8_t[?]", fb_size)
ffi.copy(backup, ptr, fb_size)

local upd = ffi.new("struct mxcfb_update_data_rex")
local mdata = ffi.new("struct mxcfb_update_marker_data")
local marker = 0x71000001

local function run_mode(wf, um, flags)
  local times = {}
  for r = 1, 3 do
    ffi.fill(ptr, fb_size, (r % 2 == 1) and 0x20 or 0xE0)
    ffi.fill(upd, ffi.sizeof(upd))
    upd.update_region.width = 1072; upd.update_region.height = 1448
    upd.waveform_mode = wf; upd.update_mode = um; upd.update_marker = marker
    upd.temp = 4096; upd.flags = flags
    local t0 = now_ms()
    C.ioctl(fd, MXCFB_SEND_UPDATE_REX, upd)
    mdata.update_marker = marker; mdata.collision_test = 0
    C.ioctl(fd, MXCFB_WAIT_FOR_UPDATE_COMPLETE, mdata)
    times[r] = now_ms() - t0
    marker = marker + 1
    C.usleep(50000)
  end
  table.sort(times)
  return times[2] -- median of 3
end

local temps = { 4096, 31, 34, 38, 42, 48 }
local ok, err = pcall(function()
  print("temp_set,temp_index,A2_full_ms,DU_full_ms,GLR16_full_ms,GC16_full_ms")
  for _, t in ipairs(temps) do
    wfile(TEMP_OVR, tostring(t))
    C.usleep(50000)
    local a2 = run_mode(6, 0, 0)
    local du = run_mode(1, 0, 0)
    local glr = run_mode(4, 0, 32768)
    local gc = run_mode(2, 1, 0)
    local tr = rfile("/proc/eink/waveform/temperature")
    local idx = tr:match("temp_index=(%d+)") or "?"
    print(string.format("%d,%s,%.1f,%.1f,%.1f,%.1f", t, idx, a2, du, glr, gc))
  end
end)

wfile(TEMP_OVR, "4096")
ffi.copy(ptr, backup, fb_size)
ffi.fill(upd, ffi.sizeof(upd))
upd.update_region.width = 1072; upd.update_region.height = 1448
upd.waveform_mode = 2; upd.update_mode = 1; upd.update_marker = marker; upd.temp = 4096
C.ioctl(fd, MXCFB_SEND_UPDATE_REX, upd)
mdata.update_marker = marker; C.ioctl(fd, MXCFB_WAIT_FOR_UPDATE_COMPLETE, mdata)
C.munmap(map, fb_size); C.close(fd)
if not ok then io.stderr:write("ERR: " .. tostring(err) .. "\n"); os.exit(1) end
