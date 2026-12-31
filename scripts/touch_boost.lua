#!/usr/bin/env luajit
-- Zero-idle-overhead Goodix touch-to-996MHz booster for Kindle PW4 (imx6sll-rex)
-- Blocks inside kernel read() on /dev/input/event2 (0% CPU, 0 wakeups when idle).
-- On BTN_TOUCH press, writes "1" to Lab126's built-in ondemand/override (2000ms boost).

local ffi = require("ffi")
ffi.cdef[[
struct input_event {
  int32_t tv_sec;
  int32_t tv_usec;
  uint16_t type;
  uint16_t code;
  int32_t value;
};
int open(const char *pathname, int flags);
int close(int fd);
long read(int fd, void *buf, size_t count);
long write(int fd, const void *buf, size_t count);
]]

local C = ffi.C
local O_RDONLY = 0
local O_WRONLY = 1
local EV_KEY = 1
local BTN_TOUCH = 330

local ev_fd = C.open("/dev/input/event2", O_RDONLY)
if ev_fd < 0 then os.exit(1) end

local ovr_path = "/sys/devices/system/cpu/cpufreq/ondemand/override"
local one = ffi.new("char[2]", "1\n")
local ev = ffi.new("struct input_event")
local ev_sz = ffi.sizeof(ev)

local function pulse_override()
  local fd = C.open(ovr_path, O_WRONLY)
  if fd >= 0 then
    C.write(fd, one, 2)
    C.close(fd)
  end
end

while true do
  local n = C.read(ev_fd, ev, ev_sz)
  if n == ev_sz then
    if ev.type == EV_KEY and ev.code == BTN_TOUCH and ev.value == 1 then
      pulse_override()
    end
  elseif n < 0 then
    break
  end
end

C.close(ev_fd)
