#!/usr/bin/env luajit
-- set_epdc_pwrdown.lua — set EPDC pwrdown_delay (FP9929 keep-warm) on Kindle PW4.
-- Usage: luajit set_epdc_pwrdown.lua [delay_ms]   (clamped to 0..5000, default 0)

local ffi = require("ffi")

ffi.cdef[[
int open(const char *pathname, int flags);
int close(int fd);
int ioctl(int fd, unsigned long request, ...);
]]

local C = ffi.C
local O_RDWR = 2
local FB_PATH = "/dev/fb0"
local MXCFB_SET_PWRDOWN_DELAY = 0x40044630

local function die(msg)
  io.stderr:write(msg .. "\n")
  os.exit(1)
end

local val = 0
if arg[1] ~= nil then
  val = tonumber(arg[1])
  if val == nil or val ~= val then
    die("usage: luajit set_epdc_pwrdown.lua [delay_ms]")
  end
end
val = math.floor(val)
if val < 0 then val = 0 end
if val > 5000 then val = 5000 end

local fd = C.open(FB_PATH, O_RDWR)
if fd < 0 then
  die(string.format("open(%s) failed: errno=%d", FB_PATH, ffi.errno()))
end

local req = ffi.new("unsigned long", MXCFB_SET_PWRDOWN_DELAY)
local delay = ffi.new("int32_t[1]", val)
local rc = C.ioctl(fd, req, delay)
local err = ffi.errno()
C.close(fd)

if rc ~= 0 then
  die(string.format("ioctl(MXCFB_SET_PWRDOWN_DELAY) failed: rc=%d errno=%d", rc, err))
end

print("pwrdown_delay_ms=" .. tostring(val))
