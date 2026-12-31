#!/usr/bin/env luajit
-- Detached Power & Idle Residency Logger for Kindle Paperwhite 4
-- Usage: luajit /tmp/bench_power.lua <wifi_on|wifi_off> <out_json_path> [settle_s] [duration_s]

local ffi = require("ffi")
ffi.cdef[[
int usleep(unsigned int usec);
]]
local C = ffi.C

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  if s then s = (s:gsub("%s+$", "")) end
  return s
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

local function parse_stat_counters()
  local s = read_file("/proc/stat") or ""
  return {
    ctxt = tonumber(s:match("ctxt%s+(%d+)") or "0"),
    intr = tonumber(s:match("intr%s+(%d+)") or "0"),
  }
end

local function parse_time_in_state()
  local s = read_file("/sys/devices/system/cpu/cpu0/cpufreq/stats/time_in_state") or ""
  local m = {}
  for freq, ticks in s:gmatch("(%d+)%s+(%d+)") do m[freq] = tonumber(ticks) end
  return m
end

local function parse_cpuidle()
  local m = {}
  for i = 0, 4 do
    local v = read_file("/sys/devices/system/cpu/cpu0/cpuidle/state" .. i .. "/time")
    if v then m["state" .. i] = tonumber(v) end
  end
  return m
end

local mode = arg[1] or "wifi_on"
local out_path = arg[2] or "/tmp/bench_power.json"
local settle_s = tonumber(arg[3] or "30")
local duration_s = tonumber(arg[4] or (mode == "wifi_off" and "90" or "60"))

local out = {
  schema_version = 2,
  mode = mode,
  settle_s = settle_s,
  duration_s = duration_s,
  frontlight_raw = tonumber(read_file("/sys/class/backlight/bl/brightness") or "-1"),
  governor = read_file("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor") or "",
  busfreq = read_file("/sys/devices/soc0/soc/soc:busfreq/enable") or "",
}

local ok, err = pcall(function()
  if mode == "wifi_off" then
    os.execute("lipc-set-prop com.lab126.cmd wirelessEnable 0 2>/dev/null")
  end

  -- Settle window
  for _ = 1, settle_s do C.usleep(1000000) end

  local stat0 = parse_stat_counters()
  local tis0 = parse_time_in_state()
  local idle0 = parse_cpuidle()
  local bat0 = read_file("/sys/class/power_supply/bd71827_bat/uevent") or ""
  local charge0 = tonumber(bat0:match("POWER_SUPPLY_CHARGE_NOW=(%d+)") or "0")

  local ma_samples, mw_samples, mv_samples, soc_temps, bat_temps = {}, {}, {}, {}, {}
  local n_samples = math.max(1, math.floor(duration_s / 2))
  for i = 1, n_samples do
    local bat = read_file("/sys/class/power_supply/bd71827_bat/uevent") or ""
    local uv = tonumber(bat:match("POWER_SUPPLY_VOLTAGE_NOW=(%d+)") or "0")
    local ua = tonumber(bat:match("POWER_SUPPLY_CURRENT_NOW=([-%d]+)") or "0")
    ma_samples[i] = ua / 1000.0
    mv_samples[i] = uv / 1000.0
    mw_samples[i] = (uv * ua) / 1e9
    bat_temps[i] = tonumber(read_file("/sys/class/thermal/thermal_zone0/temp") or "0") / 1000.0
    soc_temps[i] = tonumber(read_file("/sys/class/thermal/thermal_zone1/temp") or "0") / 1000.0
    if i < n_samples then C.usleep(2000000) end
  end

  local stat1 = parse_stat_counters()
  local tis1 = parse_time_in_state()
  local idle1 = parse_cpuidle()
  local bat1 = read_file("/sys/class/power_supply/bd71827_bat/uevent") or ""
  local charge1 = tonumber(bat1:match("POWER_SUPPLY_CHARGE_NOW=(%d+)") or "0")

  local tis_d, idle_d = {}, {}
  for k, v in pairs(tis1) do tis_d[k] = v - (tis0[k] or 0) end
  for k, v in pairs(idle1) do idle_d[k] = v - (idle0[k] or 0) end

  out.bat_status = bat1:match("POWER_SUPPLY_STATUS=([^\n]+)") or "Unknown"
  out.bat_capacity_pct = tonumber(bat1:match("POWER_SUPPLY_CAPACITY=(%d+)") or "0")
  out.charge_delta_uah = charge1 - charge0
  out.current_ma = stats(ma_samples)
  out.power_mw = stats(mw_samples)
  out.voltage_mv = stats(mv_samples)
  out.soc_temp_c = stats(soc_temps)
  out.bat_temp_c = stats(bat_temps)
  out.ctxt_per_s = (stat1.ctxt - stat0.ctxt) / duration_s
  out.intr_per_s = (stat1.intr - stat0.intr) / duration_s
  out.time_in_state_delta_10ms = tis_d
  out.cpuidle_delta_us = idle_d
  out.timestamp = cmd_out("date -u +%Y-%m-%dT%H:%M:%SZ")
end)

if mode == "wifi_off" then
  os.execute("lipc-set-prop com.lab126.cmd wirelessEnable 1 2>/dev/null")
end

if not ok then out.error = tostring(err) end

local tmp = out_path .. ".tmp"
local f = io.open(tmp, "w")
if f then
  f:write(to_json(out))
  f:close()
  os.rename(tmp, out_path)
end
