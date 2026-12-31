#!/usr/bin/env luajit
-- Benchmark Suite v2 — Kindle Paperwhite 4 (imx6sll-rex) Hardware & OS Core Benchmarks
-- Runs on-device via /mnt/us/koreader/luajit. Prints validated JSON to stdout.

local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
typedef long time_t;
struct timespec { time_t tv_sec; long tv_nsec; };
int clock_gettime(int clk_id, struct timespec *tp);
int usleep(unsigned int usec);
int open(const char *pathname, int flags);
int close(int fd);
int ioctl(int fd, unsigned long request, ...);
int fsync(int fd);
int fileno(void *stream);
void *mmap(void *addr, size_t length, int prot, int flags, int fd, long offset);
int munmap(void *addr, size_t length);

struct mxcfb_rect {
  uint32_t top;
  uint32_t left;
  uint32_t width;
  uint32_t height;
};
struct mxcfb_alt_buffer_data {
  uint32_t phys_addr;
  uint32_t width;
  uint32_t height;
  struct mxcfb_rect alt_update_region;
};
struct mxcfb_update_data_rex {
  struct mxcfb_rect update_region;
  uint32_t waveform_mode;
  uint32_t update_mode;
  uint32_t update_marker;
  int temp;
  unsigned int flags;
  int dither_mode;
  int quant_bit;
  struct mxcfb_alt_buffer_data alt_buffer_data;
  uint32_t hist_bw_waveform_mode;
  uint32_t hist_gray_waveform_mode;
};
struct mxcfb_update_marker_data {
  uint32_t update_marker;
  uint32_t collision_test;
};
]]

local C = ffi.C
local CLOCK_MONOTONIC = 1
local CLOCK_PROCESS_CPUTIME_ID = 2
local O_RDWR = 2
local PROT_READ, PROT_WRITE = 1, 2
local MAP_SHARED = 1

local MXCFB_SEND_UPDATE_REX = 1079002670
local MXCFB_WAIT_FOR_UPDATE_COMPLETE = 3221767727
local TEMP_USE_AMBIENT = 4096
local EPDC_FLAG_USE_ZELDA_REGAL = 32768
local EPDC_DEBUG_PATH = "/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc/mxc_epdc_debug"

local ts_mono = ffi.new("struct timespec")
local ts_cpu = ffi.new("struct timespec")

local function now_ms()
  C.clock_gettime(CLOCK_MONOTONIC, ts_mono)
  return tonumber(ts_mono.tv_sec) * 1000.0 + tonumber(ts_mono.tv_nsec) / 1e6
end

local function cpu_ms()
  C.clock_gettime(CLOCK_PROCESS_CPUTIME_ID, ts_cpu)
  return tonumber(ts_cpu.tv_sec) * 1000.0 + tonumber(ts_cpu.tv_nsec) / 1e6
end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  if s then s = (s:gsub("%s+$", "")) end
  return s
end

local function write_file(path, val)
  local f = io.open(path, "w")
  if not f then return false end
  local ok = f:write(val)
  f:close()
  return ok ~= nil
end

local function cmd_out(cmd)
  local p = io.popen(cmd)
  if not p then return "" end
  local s = p:read("*a")
  p:close()
  local res = (s or ""):gsub("%s+$", "")
  return res
end

local function stats(arr)
  local n = #arr
  if n == 0 then
    return { n = 0, min = nil, p50 = nil, p95 = nil, max = nil, mean = nil, stddev = nil, samples = {} }
  end
  local sorted = {}
  local sum = 0
  for i = 1, n do
    sorted[i] = arr[i]
    sum = sum + arr[i]
  end
  table.sort(sorted)
  local mean = sum / n
  local var = 0
  for i = 1, n do
    local d = arr[i] - mean
    var = var + d * d
  end
  local stddev = (n > 1) and math.sqrt(var / (n - 1)) or 0
  local function pct(p)
    local idx = math.ceil(p * n)
    if idx < 1 then idx = 1 end
    if idx > n then idx = n end
    return sorted[idx]
  end
  return {
    n = n,
    min = sorted[1],
    p50 = pct(0.50),
    p95 = pct(0.95),
    max = sorted[n],
    mean = mean,
    stddev = stddev,
    samples = arr,
  }
end

local function json_escape(s)
  return tostring(s):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n'):gsub('\r', '\\r'):gsub('\t', '\\t')
end

local function to_json(v)
  local t = type(v)
  if t == "nil" then return "null"
  elseif t == "boolean" then return v and "true" or "false"
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "null" end
    local s = string.format("%.3f", v)
    s = (s:gsub("%.000$", ""))
    return s
  elseif t == "string" then return '"' .. json_escape(v) .. '"'
  elseif t == "table" then
    local is_arr = true
    local n = 0
    for k, _ in pairs(v) do
      if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then is_arr = false; break end
      if k > n then n = k end
    end
    local parts = {}
    if is_arr and n > 0 then
      for i = 1, n do parts[i] = to_json(v[i]) end
      return "[" .. table.concat(parts, ",") .. "]"
    else
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      for _, k in ipairs(keys) do
        parts[#parts + 1] = '"' .. json_escape(k) .. '":' .. to_json(v[k])
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end
  end
  return "null"
end

local function parse_time_in_state()
  local s = read_file("/sys/devices/system/cpu/cpu0/cpufreq/stats/time_in_state") or ""
  local m = {}
  for freq, ticks in s:gmatch("(%d+)%s+(%d+)") do
    m[freq] = tonumber(ticks)
  end
  return m
end

local function parse_cpuidle()
  local m = {}
  for i = 0, 4 do
    local p = "/sys/devices/system/cpu/cpu0/cpuidle/state" .. i .. "/time"
    local v = read_file(p)
    if v then m["state" .. i] = tonumber(v) end
  end
  return m
end

local function parse_meminfo()
  local s = read_file("/proc/meminfo") or ""
  local m = {}
  for k, v in s:gmatch("([%w_]+):%s+(%d+)%s+kB") do
    m[k] = tonumber(v)
  end
  return m
end

local function parse_vmstat()
  local s = read_file("/proc/vmstat") or ""
  local m = {}
  for _, key in ipairs({ "pswpin", "pswpout", "pgmajfault" }) do
    local v = s:match(key .. "%s+(%d+)")
    m[key] = tonumber(v or "0")
  end
  return m
end

local function parse_epd_temp()
  local raw = read_file("/proc/eink/waveform/temperature") or ""
  local idx = tonumber(raw:match("temp_index=(%d+)") or "-1")
  local epd_c = tonumber(raw:match("EPD%(([-%d]+)") or "-999")
  return raw, idx, epd_c
end

-- 1. System Snapshot
local function collect_system(workload_mode)
  local mem = parse_meminfo()
  local bat = read_file("/sys/class/power_supply/bd71827_bat/uevent") or ""
  local bat_status = bat:match("POWER_SUPPLY_STATUS=([^\n]+)") or "Unknown"
  local cap = tonumber(bat:match("POWER_SUPPLY_CAPACITY=(%d+)") or "0")
  local volt = tonumber(bat:match("POWER_SUPPLY_VOLTAGE_NOW=(%d+)") or "0")
  local cur_now = tonumber(bat:match("POWER_SUPPLY_CURRENT_NOW=([-%d]+)") or "0")
  local cur_avg = tonumber(bat:match("POWER_SUPPLY_CURRENT_AVG=([-%d]+)") or "0")
  local charge_now = tonumber(bat:match("POWER_SUPPLY_CHARGE_NOW=(%d+)") or "0")

  local procs = tonumber(cmd_out("ps | wc -l")) or 0
  local upstart_running = tonumber(cmd_out("initctl list 2>/dev/null | grep -c 'start/running'")) or 0
  local epd_raw, epd_idx, epd_c = parse_epd_temp()

  local top_rss = {}
  local ps_out = cmd_out("ps -o pid,rss,comm | awk 'NR>1 && $2>0' | sort -k2 -rn | head -n 15")
  for line in ps_out:gmatch("[^\n]+") do
    local pid, rss, comm = line:match("^%s*(%d+)%s+(%d+)%s+(.+)$")
    if pid then
      top_rss[#top_rss + 1] = { pid = tonumber(pid), rss_kb = tonumber(rss), comm = comm }
    end
  end

  local mods = {}
  local mod_txt = read_file("/proc/modules") or ""
  for name in mod_txt:gmatch("([^\n ]+)%s+%d+") do
    mods[#mods + 1] = name
  end

  local function df_avail_kb(path)
    local out = cmd_out("df -k " .. path .. " 2>/dev/null | awk 'NR==2{print $4}'")
    return tonumber(out) or -1
  end

  local gov = read_file("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor") or ""
  local interactive_params = {}
  if gov == "interactive" then
    for _, k in ipairs({ "go_hispeed_load", "hispeed_freq", "min_sample_time", "timer_rate", "above_hispeed_delay" }) do
      local v = read_file("/sys/devices/system/cpu/cpufreq/interactive/" .. k)
      if v then interactive_params[k] = v end
    end
  end

  local jit_on = false
  if jit and jit.status then jit_on = jit.status() end

  return {
    timestamp = cmd_out("date -u +%Y-%m-%dT%H:%M:%SZ"),
    uptime = read_file("/proc/uptime"),
    loadavg = read_file("/proc/loadavg"),
    workload_mode = workload_mode or "unknown",
    jit_enabled = jit_on,
    mem_total_kb = mem.MemTotal or 0,
    mem_available_kb = mem.MemAvailable or 0,
    mem_free_kb = mem.MemFree or 0,
    mem_buffers_kb = mem.Buffers or 0,
    mem_cached_kb = mem.Cached or 0,
    mem_shmem_kb = mem.Shmem or 0,
    mem_sreclaimable_kb = mem.SReclaimable or 0,
    swap_total_kb = mem.SwapTotal or 0,
    swap_used_kb = (mem.SwapTotal or 0) - (mem.SwapFree or 0),
    zram0 = {
      orig_data_size = tonumber(read_file("/sys/block/zram0/orig_data_size") or "0"),
      compr_data_size = tonumber(read_file("/sys/block/zram0/compr_data_size") or "0"),
      mem_used_total = tonumber(read_file("/sys/block/zram0/mem_used_total") or "0"),
    },
    vmstat = parse_vmstat(),
    proc_count = procs,
    upstart_running = upstart_running,
    top_rss_procs = top_rss,
    modules = mods,
    governor = gov,
    cur_freq_khz = tonumber(read_file("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq") or "0"),
    ondemand_up_threshold = tonumber(read_file("/sys/devices/system/cpu/cpufreq/ondemand/up_threshold") or "-1"),
    ondemand_sampling_rate = tonumber(read_file("/sys/devices/system/cpu/cpufreq/ondemand/sampling_rate") or "-1"),
    ondemand_io_is_busy = tonumber(read_file("/sys/devices/system/cpu/cpufreq/ondemand/io_is_busy") or "-1"),
    interactive_params = interactive_params,
    mmc = {
      scheduler = read_file("/sys/block/mmcblk1/queue/scheduler") or "",
      rotational = tonumber(read_file("/sys/block/mmcblk1/queue/rotational") or "-1"),
      read_ahead_kb = tonumber(read_file("/sys/block/mmcblk1/queue/read_ahead_kb") or "-1"),
      add_random = tonumber(read_file("/sys/block/mmcblk1/queue/add_random") or "-1"),
      iostats = tonumber(read_file("/sys/block/mmcblk1/queue/iostats") or "-1"),
      nr_requests = tonumber(read_file("/sys/block/mmcblk1/queue/nr_requests") or "-1"),
      loop0_read_ahead_kb = tonumber(read_file("/sys/block/loop0/queue/read_ahead_kb") or "-1"),
    },
    busfreq = read_file("/sys/devices/soc0/soc/soc:busfreq/enable") or "",
    vm = {
      swappiness = tonumber(read_file("/proc/sys/vm/swappiness") or "-1"),
      page_cluster = tonumber(read_file("/proc/sys/vm/page-cluster") or "-1"),
      vfs_cache_pressure = tonumber(read_file("/proc/sys/vm/vfs_cache_pressure") or "-1"),
      dirty_ratio = tonumber(read_file("/proc/sys/vm/dirty_ratio") or "-1"),
      dirty_background_ratio = tonumber(read_file("/proc/sys/vm/dirty_background_ratio") or "-1"),
    },
    epdc_temp_override = read_file("/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc/temperature_override") or "",
    epdc_temp_raw = epd_raw,
    epdc_temp_index = epd_idx,
    epdc_temp_c = epd_c,
    epdc_algo = read_file("/proc/eink/waveform/algo") or "",
    frontlight_raw = tonumber(read_file("/sys/class/backlight/bl/brightness") or "-1"),
    wifi_operstate = read_file("/sys/class/net/wlan0/operstate") or "down",
    bat_status = bat_status,
    bat_capacity_pct = cap,
    bat_voltage_uv = volt,
    bat_current_now_ua = cur_now,
    bat_current_avg_ua = cur_avg,
    bat_charge_now_uah = charge_now,
    bat_temp_mc = tonumber(read_file("/sys/class/thermal/thermal_zone0/temp") or "0"),
    soc_temp_mc = tonumber(read_file("/sys/class/thermal/thermal_zone1/temp") or "0"),
    df_avail_kb = {
      root = df_avail_kb("/"),
      var_local = df_avail_kb("/var/local"),
      mnt_us = df_avail_kb("/mnt/us"),
    },
  }
end

-- 2. CPU + DDR Memory Burst Benchmark (warmed JIT, wall vs CPU time, 8 MB DDR burst)
local function bench_cpu()
  local function alu_work(iters)
    local acc = 0.0
    local h = 2166136261
    for i = 1, iters do
      h = bit.bxor(h, bit.band(i, 0xff))
      h = (h * 16777619) % 4294967296
      acc = acc + math.sqrt(i) * 0.001
    end
    return acc + h
  end

  local ddr_size = 8 * 1024 * 1024
  local ddr_buf = ffi.new("uint8_t[?]", ddr_size)
  local function ddr_work(passes)
    local s = 0
    for p = 1, passes do
      for i = 0, ddr_size - 1, 64 do
        local v = bit.bxor(ddr_buf[i], p)
        ddr_buf[i] = v
        s = s + v
      end
    end
    return s
  end

  -- Mandatory warmup so LuaJIT compiles both loops before any timing
  local sink = alu_work(500000) + ddr_work(2)

  local tis_before = parse_time_in_state()
  local idle_before = parse_cpuidle()

  local wall_bursts, cpu_bursts, pre_freqs, post_freqs = {}, {}, {}, {}
  local preempted = 0
  for b = 1, 15 do
    C.usleep(500000) -- 500ms idle to let ondemand drop to 396 MHz
    pre_freqs[b] = tonumber(read_file("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq") or "0")
    local w0, c0 = now_ms(), cpu_ms()
    sink = sink + alu_work(500000)
    local dw, dc = now_ms() - w0, cpu_ms() - c0
    post_freqs[b] = tonumber(read_file("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq") or "0")
    wall_bursts[b] = dw
    cpu_bursts[b] = dc
    if (dw - dc) > 2.0 then preempted = preempted + 1 end
  end

  local w0, c0 = now_ms(), cpu_ms()
  sink = sink + alu_work(2000000)
  local sustained_wall = now_ms() - w0
  local sustained_cpu = cpu_ms() - c0

  -- 8 MB DDR burst (exceeds 256 KB L2 cache, exposes soc:busfreq DDR ramp)
  local ddr_wall, ddr_cpu = {}, {}
  for b = 1, 10 do
    C.usleep(500000)
    local dw0, dc0 = now_ms(), cpu_ms()
    sink = sink + ddr_work(3)
    ddr_wall[b] = now_ms() - dw0
    ddr_cpu[b] = cpu_ms() - dc0
  end

  local tis_after = parse_time_in_state()
  local idle_after = parse_cpuidle()
  local tis_delta, idle_delta = {}, {}
  for k, v in pairs(tis_after) do tis_delta[k] = v - (tis_before[k] or 0) end
  for k, v in pairs(idle_after) do idle_delta[k] = v - (idle_before[k] or 0) end

  return {
    cold_burst_wall_ms = stats(wall_bursts),
    cold_burst_cpu_ms = stats(cpu_bursts),
    preempted_count = preempted,
    pre_freqs_khz = pre_freqs,
    post_freqs_khz = post_freqs,
    sustained_wall_ms = sustained_wall,
    sustained_cpu_ms = sustained_cpu,
    ddr_8mb_wall_ms = stats(ddr_wall),
    ddr_8mb_cpu_ms = stats(ddr_cpu),
    time_in_state_delta_10ms = tis_delta,
    cpuidle_delta_us = idle_delta,
    _sink = math.floor(sink) % 1000,
  }
end

-- 3. EPDC Hardware Refresh Benchmark (300x300 + full-screen, collisions, cold/warm PMIC, sw_mitigation)
local function bench_epdc()
  local fd = C.open("/dev/fb0", O_RDWR)
  if fd < 0 then return { error = "cannot open /dev/fb0", errno = ffi.errno() } end

  local stride = tonumber(read_file("/sys/class/graphics/fb0/stride") or "1088")
  local fb_w, fb_h = 1072, 1448
  local fb_size = stride * fb_h
  local map = C.mmap(nil, fb_size, PROT_READ + PROT_WRITE, MAP_SHARED, fd, 0)
  if tonumber(ffi.cast("intptr_t", map)) == -1 then
    C.close(fd)
    return { error = "mmap /dev/fb0 failed", errno = ffi.errno() }
  end
  local ptr = ffi.cast("uint8_t*", map)

  -- Backup full framebuffer so we restore cleanly without visual corruption
  local backup = ffi.new("uint8_t[?]", fb_size)
  ffi.copy(backup, ptr, fb_size)

  local _, temp_idx_before, temp_c_before = parse_epd_temp()
  -- Use high marker range so we never collide with KOReader's markers
  local marker = 0x70000001
  local upd = ffi.new("struct mxcfb_update_data_rex")
  local mdata = ffi.new("struct mxcfb_update_marker_data")

  local function fill_rect(x0, y0, w, h, val)
    for y = y0, y0 + h - 1 do
      ffi.fill(ptr + y * stride + x0, w, val)
    end
  end

  local function do_update(x0, y0, w, h, wf, um, flags, wait)
    ffi.fill(upd, ffi.sizeof(upd))
    upd.update_region.left = x0
    upd.update_region.top = y0
    upd.update_region.width = w
    upd.update_region.height = h
    upd.waveform_mode = wf
    upd.update_mode = um
    upd.update_marker = marker
    upd.temp = TEMP_USE_AMBIENT
    upd.flags = flags or 0
    local cur_marker = marker
    marker = marker + 1

    local t0 = now_ms()
    local rc1 = C.ioctl(fd, MXCFB_SEND_UPDATE_REX, upd)
    local t1 = now_ms()
    local err1 = (rc1 ~= 0) and ffi.errno() or 0
    local rc2, err2, col, t2 = 0, 0, 0, t1
    if wait and rc1 == 0 then
      mdata.update_marker = cur_marker
      mdata.collision_test = 0
      rc2 = C.ioctl(fd, MXCFB_WAIT_FOR_UPDATE_COMPLETE, mdata)
      t2 = now_ms()
      err2 = (rc2 ~= 0) and ffi.errno() or 0
      col = tonumber(mdata.collision_test)
    end
    return {
      marker = cur_marker,
      send_ms = t1 - t0,
      total_ms = t2 - t0,
      rc1 = rc1, err1 = err1,
      rc2 = rc2, err2 = err2,
      collision = col,
    }
  end

  local results = { modes = {}, errors = 0 }

  local mode_specs = {
    { name = "A2_300",       w = 300,  h = 300,  wf = 6, um = 0, flags = 0 },
    { name = "DU_300",       w = 300,  h = 300,  wf = 1, um = 0, flags = 0 },
    { name = "GL16_300",     w = 300,  h = 300,  wf = 3, um = 0, flags = 0 },
    { name = "GLR16_300",    w = 300,  h = 300,  wf = 4, um = 0, flags = EPDC_FLAG_USE_ZELDA_REGAL },
    { name = "A2_full",      w = fb_w, h = fb_h, wf = 6, um = 0, flags = 0 },
    { name = "DU_full",      w = fb_w, h = fb_h, wf = 1, um = 0, flags = 0 },
    { name = "GLR16_full",   w = fb_w, h = fb_h, wf = 4, um = 0, flags = EPDC_FLAG_USE_ZELDA_REGAL },
    { name = "GC16_full",    w = fb_w, h = fb_h, wf = 2, um = 1, flags = 0 },
  }

  for _, m in ipairs(mode_specs) do
    local sends, totals, cols, errs = {}, {}, 0, 0
    for r = 1, 5 do
      fill_rect(0, 0, m.w, m.h, (r % 2 == 1) and 0x20 or 0xE0)
      local res = do_update(0, 0, m.w, m.h, m.wf, m.um, m.flags, true)
      if res.rc1 == -1 or res.rc2 == -1 then
        errs = errs + 1
        results.errors = results.errors + 1
      else
        sends[#sends + 1] = res.send_ms
        totals[#totals + 1] = res.total_ms
        if res.collision ~= 0 then cols = cols + 1 end
      end
      C.usleep(80000)
    end
    results.modes[m.name] = {
      send_ms = stats(sends),
      total_ms = stats(totals),
      collisions = cols,
      errors = errs,
    }
  end

  -- Overlapping collision subtest (for Phase 3B hrtimer collision retries)
  local col_totals, col_hits = {}, 0
  for r = 1, 5 do
    fill_rect(0, 0, 300, 300, (r % 2 == 1) and 0x10 or 0xF0)
    local t0 = now_ms()
    local u1 = do_update(0, 0, 300, 300, 3, 0, 0, false)
    C.usleep(20000) -- 20ms overlap
    fill_rect(100, 100, 300, 300, (r % 2 == 1) and 0x80 or 0x30)
    local u2 = do_update(100, 100, 300, 300, 3, 0, 0, false)
    -- Wait for both markers
    mdata.update_marker = u1.marker; mdata.collision_test = 0
    C.ioctl(fd, MXCFB_WAIT_FOR_UPDATE_COMPLETE, mdata)
    if mdata.collision_test ~= 0 then col_hits = col_hits + 1 end
    mdata.update_marker = u2.marker; mdata.collision_test = 0
    C.ioctl(fd, MXCFB_WAIT_FOR_UPDATE_COMPLETE, mdata)
    if mdata.collision_test ~= 0 then col_hits = col_hits + 1 end
    col_totals[#col_totals + 1] = now_ms() - t0
    C.usleep(120000)
  end
  results.collision_overlap = { total_ms = stats(col_totals), collision_hits = col_hits }

  -- Cold-PMIC (6s idle) vs Warm-PMIC (1.5s idle) subtest (for Phase 3B fp9929 keep-warm)
  local cold_pmic, warm_pmic = {}, {}
  for r = 1, 2 do
    C.usleep(6000000) -- 6s idle so fp9929 rails power down
    fill_rect(0, 0, 300, 300, (r % 2 == 1) and 0x00 or 0xFF)
    local u_cold = do_update(0, 0, 300, 300, 1, 0, 0, true)
    cold_pmic[#cold_pmic + 1] = u_cold.total_ms
    C.usleep(1500000) -- 1.5s reading-cadence gap
    fill_rect(0, 0, 300, 300, (r % 2 == 1) and 0xFF or 0x00)
    local u_warm = do_update(0, 0, 300, 300, 1, 0, 0, true)
    warm_pmic[#warm_pmic + 1] = u_warm.total_ms
  end
  results.pmic_powerup = { cold_6s_ms = stats(cold_pmic), warm_1_5s_ms = stats(warm_pmic) }

  -- sw_mitigation subtest (mxc_epdc_debug=1 around 3 full-screen GLR16 updates, always restored to 0)
  local sw_samples = {}
  local ok_sw, err_sw = pcall(function()
    local d0 = cmd_out("dmesg | tail -n 1")
    local last_ts = tonumber(d0:match("^%[%s*([%d%.]+)%]") or "0")
    write_file(EPDC_DEBUG_PATH, "1")
    for r = 1, 3 do
      fill_rect(0, 0, fb_w, fb_h, (r % 2 == 1) and 0x30 or 0xD0)
      do_update(0, 0, fb_w, fb_h, 4, 0, EPDC_FLAG_USE_ZELDA_REGAL, true)
      C.usleep(80000)
    end
    write_file(EPDC_DEBUG_PATH, "0")
    local dlog = cmd_out("dmesg | grep -E 'Algorithm processing needed|epdc_working_buffer_update|mxc_epdc_pixel_pre_process' | tail -n 30")
    local t_algo = nil
    for line in dlog:gmatch("[^\n]+") do
      local ts = tonumber(line:match("^%[%s*([%d%.]+)%]") or "0")
      if ts > last_ts then
        if line:find("Algorithm processing needed 1") then
          t_algo = ts
        elseif t_algo and (line:find("epdc_working_buffer_update") or line:find("mxc_epdc_pixel_pre_process")) then
          local dt = (ts - t_algo) * 1000.0
          if dt > 0 and dt < 200 then sw_samples[#sw_samples + 1] = dt end
          t_algo = nil
        end
      end
    end
  end)
  write_file(EPDC_DEBUG_PATH, "0") -- unconditional safety restore
  results.sw_mitigation = { ok = ok_sw, err = ok_sw and nil or tostring(err_sw), ms = stats(sw_samples) }

  -- Restore full framebuffer and wait cleanly for restore completion
  ffi.copy(ptr, backup, fb_size)
  do_update(0, 0, fb_w, fb_h, 2, 1, 0, true)
  C.munmap(map, fb_size)
  C.close(fd)

  local _, temp_idx_after, temp_c_after = parse_epd_temp()
  results.temp_before = { index = temp_idx_before, epd_c = temp_c_before }
  results.temp_after = { index = temp_idx_after, epd_c = temp_c_after }
  return results
end

-- 4. Storage I/O Benchmark (runs LAST so drop_caches=3 never pollutes earlier tests)
local function bench_storage()
  local fixture_us = "/mnt/us/bench/test_16m.bin"
  local fixture_base = "/mnt/base-us/bench/test_16m.bin"
  local fixture_var = "/var/local/.bench_16m.bin"
  local size_mb = 16
  local size_bytes = size_mb * 1024 * 1024

  os.execute("mkdir -p /mnt/us/bench")
  -- Create reproducible 16 MB fixture once if missing or wrong size
  local fchk = io.open(fixture_us, "rb")
  local need_create = true
  if fchk then
    local sz = fchk:seek("end")
    fchk:close()
    if sz == size_bytes then need_create = false end
  end
  if need_create then
    local fw = io.open(fixture_us, "wb")
    if fw then
      local blk = string.rep("0123456789ABCDEF", 4096) -- 64 KB deterministic block
      for _ = 1, size_mb * 16 do fw:write(blk) end
      fw:flush()
      C.fsync(C.fileno(fw))
      fw:close()
    end
  end
  -- Temp copy on /var/local (ext3) for direct ext3 comparison
  os.execute("cp '" .. fixture_base .. "' '" .. fixture_var .. "' && sync")

  local function drop_caches()
    local rc = os.execute("sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null")
    return rc == 0 or rc == true
  end

  local function seq_read_trials(path, cold, max_bytes, trials)
    local arr = {}
    for _ = 1, trials do
      if cold then drop_caches() end
      local f = io.open(path, "rb")
      if not f then return { error = "open failed: " .. path } end
      local t0 = now_ms()
      local total = 0
      while total < max_bytes do
        local chunk = f:read(65536)
        if not chunk then break end
        total = total + #chunk
      end
      local dt = now_ms() - t0
      f:close()
      arr[#arr + 1] = dt
    end
    return stats(arr)
  end

  local function rand4k_read_trials(path, ops, trials)
    local arr = {}
    local max_page = math.floor(size_bytes / 4096) - 1
    for _ = 1, trials do
      drop_caches()
      local f = io.open(path, "rb")
      if not f then return { error = "open failed: " .. path } end
      local seed = 1234567
      local t0 = now_ms()
      for _ = 1, ops do
        seed = (seed * 1103515245 + 12345) % 2147483648
        local off = (seed % max_page) * 4096
        f:seek("set", off)
        f:read(4096)
      end
      local dt = now_ms() - t0
      f:close()
      arr[#arr + 1] = dt
    end
    return stats(arr)
  end

  local function meta_walk_trials(dir, cold, trials)
    local arr = {}
    for _ = 1, trials do
      if cold then drop_caches() end
      local t0 = now_ms()
      os.execute("ls -laR '" .. dir .. "' >/dev/null 2>&1")
      arr[#arr + 1] = now_ms() - t0
    end
    return stats(arr)
  end

  local function small_sync_writes(path, count, trials)
    local arr = {}
    local blk = string.rep("S", 4096)
    for _ = 1, trials do
      local t0 = now_ms()
      local f = io.open(path, "wb")
      if not f then return { error = "open failed: " .. path } end
      local fd = C.fileno(f)
      for _ = 1, count do
        f:write(blk)
        f:flush()
        C.fsync(fd)
      end
      local dt = now_ms() - t0
      f:close()
      os.remove(path)
      arr[#arr + 1] = dt
    end
    return stats(arr)
  end

  local function bulk_write_fsync(path, mb, trials)
    local arr = {}
    local blk = string.rep("W", 65536)
    for _ = 1, trials do
      local t0 = now_ms()
      local f = io.open(path, "wb")
      if not f then return { error = "open failed: " .. path } end
      for _ = 1, mb * 16 do f:write(blk) end
      f:flush()
      C.fsync(C.fileno(f))
      local dt = now_ms() - t0
      f:close()
      os.remove(path)
      arr[#arr + 1] = dt
    end
    return stats(arr)
  end

  local res = {
    fixture_bytes = size_bytes,
    seq_cold_ms = {
      fuse_us = seq_read_trials(fixture_us, true, size_bytes, 5),
      vfat_base = seq_read_trials(fixture_base, true, size_bytes, 5),
      ext3_var_local = seq_read_trials(fixture_var, true, size_bytes, 5),
      raw_mmcblk1p8 = seq_read_trials("/dev/mmcblk1p8", true, size_bytes, 5),
    },
    seq_warm_ms = {
      fuse_us = seq_read_trials(fixture_us, false, size_bytes, 5),
      vfat_base = seq_read_trials(fixture_base, false, size_bytes, 5),
    },
    rand4k_500ops_cold_ms = {
      fuse_us = rand4k_read_trials(fixture_us, 500, 5),
      vfat_base = rand4k_read_trials(fixture_base, 500, 5),
      ext3_var_local = rand4k_read_trials(fixture_var, 500, 5),
    },
    meta_walk_plugins_ms = {
      cold = meta_walk_trials("/mnt/us/koreader/plugins", true, 5),
      warm = meta_walk_trials("/mnt/us/koreader/plugins", false, 5),
    },
    sync_write_64x4k_ms = {
      tmpfs = small_sync_writes("/tmp/.bench_s.tmp", 64, 3),
      ext3_var_local = small_sync_writes("/var/local/.bench_s.tmp", 64, 3),
      vfat_base = small_sync_writes("/mnt/base-us/.bench_s.tmp", 64, 3),
      fuse_us = small_sync_writes("/mnt/us/.bench_s.tmp", 64, 3),
    },
    bulk_write_2mb_fsync_ms = {
      tmpfs = bulk_write_fsync("/tmp/.bench_w.tmp", 2, 3),
      ext3_var_local = bulk_write_fsync("/var/local/.bench_w.tmp", 2, 3),
      vfat_base = bulk_write_fsync("/mnt/base-us/.bench_w.tmp", 2, 3),
      fuse_us = bulk_write_fsync("/mnt/us/.bench_w.tmp", 2, 3),
    },
  }

  os.remove(fixture_var)
  return res
end

local stage = arg[1] or "unnamed"
local workload_mode = arg[2] or "koreader_asap"

local out = {
  schema_version = 2,
  stage = stage,
  system = collect_system(workload_mode),
  cpu = bench_cpu(),
  epdc = bench_epdc(),
  storage = bench_storage(),
}

print(to_json(out))
