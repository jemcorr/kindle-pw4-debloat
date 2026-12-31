#!/usr/bin/env luajit
-- Reader-Agnostic Touch-to-Screen-Event Benchmark (Goodix /dev/input/event2 -> EPDC dmesg)
-- Benchmarks whatever reader is currently open on screen (KOReader, Stock UI, Plato/Aristotle).
-- Runs on-device via /mnt/us/koreader/luajit. Prints JSON to stdout.

local ffi = require("ffi")

ffi.cdef[[
typedef long time_t;
struct timespec { time_t tv_sec; long tv_nsec; };
struct input_event {
  int32_t tv_sec;
  int32_t tv_usec;
  uint16_t type;
  uint16_t code;
  int32_t value;
};
int clock_gettime(int clk_id, struct timespec *tp);
int usleep(unsigned int usec);
int open(const char *pathname, int flags);
int close(int fd);
long write(int fd, const void *buf, size_t count);
]]

local C = ffi.C
local O_WRONLY = 1
local EV_SYN, EV_KEY, EV_ABS = 0, 1, 3
local SYN_REPORT = 0
local BTN_TOUCH = 330
local ABS_MT_POSITION_X = 53
local ABS_MT_POSITION_Y = 54
local ABS_MT_TRACKING_ID = 57
local EPDC_DEBUG_PATH = "/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc/mxc_epdc_debug"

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

local CLOCK_REALTIME = 0
local ts_rt = ffi.new("struct timespec")
local function now_epoch_ms()
  C.clock_gettime(CLOCK_REALTIME, ts_rt)
  return tonumber(ts_rt.tv_sec) * 1000.0 + tonumber(ts_rt.tv_nsec) / 1e6
end

local function stats(arr)
  local n = #arr
  if n == 0 then
    return { n = 0, min = nil, p50 = nil, p95 = nil, max = nil, mean = nil, stddev = nil, samples = {} }
  end
  local sorted, sum = {}, 0
  for i = 1, n do sorted[i] = arr[i]; sum = sum + arr[i] end
  table.sort(sorted)
  local mean = sum / n
  local var = 0
  for i = 1, n do local d = arr[i] - mean; var = var + d * d end
  local stddev = (n > 1) and math.sqrt(var / (n - 1)) or 0
  local function pct(p)
    local idx = math.ceil(p * n)
    if idx < 1 then idx = 1 elseif idx > n then idx = n end
    return sorted[idx]
  end
  return { n = n, min = sorted[1], p50 = pct(0.50), p95 = pct(0.95), max = sorted[n], mean = mean, stddev = stddev, samples = arr }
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
    return (string.format("%.3f", v):gsub("%.000$", ""))
  elseif t == "string" then return '"' .. json_escape(v) .. '"'
  elseif t == "table" then
    local is_arr, n = true, 0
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
      for _, k in ipairs(keys) do parts[#parts + 1] = '"' .. json_escape(k) .. '":' .. to_json(v[k]) end
      return "{" .. table.concat(parts, ",") .. "}"
    end
  end
  return "null"
end

local ev = ffi.new("struct input_event")
local function emit(fd, typ, code, val)
  ev.tv_sec = 0; ev.tv_usec = 0
  ev.type = typ; ev.code = code; ev.value = val
  C.write(fd, ev, ffi.sizeof(ev))
end

local function inject_tap(fd, x, y, hold_us)
  emit(fd, EV_ABS, ABS_MT_TRACKING_ID, 0)
  emit(fd, EV_ABS, ABS_MT_POSITION_X, x)
  emit(fd, EV_ABS, ABS_MT_POSITION_Y, y)
  emit(fd, EV_KEY, BTN_TOUCH, 1)
  emit(fd, EV_SYN, SYN_REPORT, 0)
  C.usleep(hold_us or 30000)
  local t_lift = now_epoch_ms()
  emit(fd, EV_ABS, ABS_MT_TRACKING_ID, -1)
  emit(fd, EV_KEY, BTN_TOUCH, 0)
  emit(fd, EV_SYN, SYN_REPORT, 0)
  return t_lift
end

local function inject_drag(fd, x1, y1, x2, y2, hold_us, steps)
  emit(fd, EV_ABS, ABS_MT_TRACKING_ID, 0)
  emit(fd, EV_ABS, ABS_MT_POSITION_X, x1)
  emit(fd, EV_ABS, ABS_MT_POSITION_Y, y1)
  emit(fd, EV_KEY, BTN_TOUCH, 1)
  emit(fd, EV_SYN, SYN_REPORT, 0)
  C.usleep(hold_us or 600000)
  for s = 1, steps do
    local x = math.floor(x1 + (x2 - x1) * (s / steps))
    local y = math.floor(y1 + (y2 - y1) * (s / steps))
    emit(fd, EV_ABS, ABS_MT_POSITION_X, x)
    emit(fd, EV_ABS, ABS_MT_POSITION_Y, y)
    emit(fd, EV_SYN, SYN_REPORT, 0)
    C.usleep(35000)
  end
  local t_lift = now_epoch_ms()
  emit(fd, EV_ABS, ABS_MT_TRACKING_ID, -1)
  emit(fd, EV_KEY, BTN_TOUCH, 0)
  emit(fd, EV_SYN, SYN_REPORT, 0)
  return t_lift
end

-- Parse dmesg for exact Lab126 mxc_epdc_fb epoch-ms start/end timestamps after t_start_ms
local function parse_epdc_events_since(t_start_ms)
  local dlog = cmd_out("dmesg | grep -E 'update start marker=|update end marker=' | tail -n 60")
  local first_dispatch, last_complete = nil, nil
  for line in dlog:gmatch("[^\n]+") do
    local st = tonumber(line:match("start time=(%d+)") or "0")
    if st and st >= (t_start_ms - 5) then
      if not first_dispatch then first_dispatch = st end
    end
    local et = tonumber(line:match("end time=(%d+)") or "0")
    if et and et >= (t_start_ms - 5) then
      last_complete = et
    end
  end
  return first_dispatch, last_complete
end

local fd = C.open("/dev/input/event2", O_WRONLY)
if fd < 0 then
  print(to_json({ error = "cannot open /dev/input/event2", errno = ffi.errno() }))
  os.exit(1)
end

local out = {
  schema_version = 2,
  stage = arg[1] or "unnamed",
  workload_mode = arg[2] or "koreader_asap",
  epd_temp = read_file("/proc/eink/waveform/temperature") or "",
}

local ok, err = pcall(function()
  write_file(EPDC_DEBUG_PATH, "1")
  C.usleep(100000)

  -- 1. Page turns (12 alternating right/left taps, 2.0s apart -> stays on same 2 pages)
  local pt_dispatch, pt_complete, pt_freq5 = {}, {}, {}
  for i = 1, 12 do
    local x = (i % 2 == 1) and 950 or 120
    local t_lift = inject_tap(fd, x, 724, 30000)
    C.usleep(5000)
    pt_freq5[#pt_freq5 + 1] = tonumber(read_file("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq") or "0")
    C.usleep(1900000)
    local d_ts, c_ts = parse_epdc_events_since(t_lift)
    if d_ts then pt_dispatch[#pt_dispatch + 1] = math.max(0, d_ts - t_lift) end
    if c_ts then pt_complete[#pt_complete + 1] = math.max(0, c_ts - t_lift) end
  end
  out.page_turns = {
    attempts = 12,
    touch_to_dispatch_ms = stats(pt_dispatch),
    touch_to_complete_ms = stats(pt_complete),
    freq_at_5ms_khz = pt_freq5,
  }

  -- 2. Menu taps (6 top-center open/close taps, 1.5s apart)
  local mn_dispatch, mn_complete = {}, {}
  for i = 1, 6 do
    local t_lift = inject_tap(fd, 536, 80, 30000)
    C.usleep(1450000)
    local d_ts, c_ts = parse_epdc_events_since(t_lift)
    if d_ts then mn_dispatch[#mn_dispatch + 1] = math.max(0, d_ts - t_lift) end
    if c_ts then mn_complete[#mn_complete + 1] = math.max(0, c_ts - t_lift) end
  end
  out.menu_taps = {
    attempts = 6,
    touch_to_dispatch_ms = stats(mn_dispatch),
    touch_to_complete_ms = stats(mn_complete),
  }

  -- 3. Highlight drags (4 press-hold-drag gestures + dismiss tap)
  local hl_dispatch, hl_complete = {}, {}
  for i = 1, 4 do
    local t_lift = inject_drag(fd, 250, 600, 800, 600, 600000, 10)
    C.usleep(1200000)
    local d_ts, c_ts = parse_epdc_events_since(t_lift)
    if d_ts then hl_dispatch[#hl_dispatch + 1] = math.max(0, d_ts - t_lift) end
    if c_ts then hl_complete[#hl_complete + 1] = math.max(0, c_ts - t_lift) end
    inject_tap(fd, 536, 1200, 30000) -- dismiss highlight popup
    C.usleep(1000000)
  end
  out.highlight_drags = {
    attempts = 4,
    touch_to_dispatch_ms = stats(hl_dispatch),
    touch_to_complete_ms = stats(hl_complete),
  }
end)

write_file(EPDC_DEBUG_PATH, "0") -- unconditional safety restore
C.close(fd)

if not ok then
  out.error = tostring(err)
end

print(to_json(out))
