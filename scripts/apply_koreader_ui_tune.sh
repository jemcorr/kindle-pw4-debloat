#!/usr/bin/env sh
# Apply or revert KOReader v2026.03 UI responsiveness settings on Kindle PW4
# Safely updates /mnt/us/koreader/settings.reader.lua (via KOReader's luajit)
# and /mnt/us/koreader/defaults.custom.lua.
#
# IMPORTANT: Run while KOReader is NOT running (otherwise KOReader overwrites
# settings.reader.lua on exit).
#
# Usage: sh apply_koreader_ui_tune.sh <apply|revert|status> [--force]

set -e

ACTION="${1:-status}"
FORCE="${2:-}"

KO_DIR="/mnt/us/koreader"
SETTINGS="$KO_DIR/settings.reader.lua"
SETTINGS_BAK="$KO_DIR/settings.reader.lua.pw4ui.bak"
CUSTOM_DEFAULTS="$KO_DIR/defaults.custom.lua"
DEAD_PERSISTENT="$KO_DIR/defaults.persistent.lua"
LUAJIT="$KO_DIR/luajit"

check_not_running() {
  if [ "$FORCE" != "--force" ] && pidof luajit >/dev/null 2>&1; then
    echo "[!] KOReader (luajit) is running. Close KOReader first (or pass --force)." >&2
    exit 1
  fi
}

apply_tune() {
  check_not_running
  if [ ! -f "$SETTINGS" ]; then
    echo "[!] Missing $SETTINGS" >&2
    exit 1
  fi
  if [ ! -x "$LUAJIT" ]; then
    echo "[!] Missing $LUAJIT" >&2
    exit 1
  fi

  if [ ! -f "$SETTINGS_BAK" ]; then
    cp "$SETTINGS" "$SETTINGS_BAK"
  fi

  "$LUAJIT" - "$SETTINGS" << 'LUAEOF'
local path = arg[1]
local chunk, err = loadfile(path)
if not chunk then
  io.stderr:write("Failed to load settings: " .. tostring(err) .. "\n")
  os.exit(1)
end
local ok, t = pcall(chunk)
if not ok or type(t) ~= "table" then
  io.stderr:write("Invalid settings table in " .. path .. "\n")
  os.exit(1)
end

-- Verified PW4 UI responsiveness settings
t["flash_ui"] = false
t["avoid_flashing_ui"] = true
t["anti_alias_ui"] = false
t["cre_header_auto_refresh"] = 0
t["ges_hold_interval_ms"] = 320
t["auto_restore_wifi"] = false
t["start_with"] = "last"
t["pw4_snappy_ui"] = true

-- Close passwordless KOReader :2222 Dropbear (-n) in favor of key-only auth / :2223 recovery SSH
t["SSH_autostart"] = false
t["SSH_allow_no_password"] = false
t["SSH_key_only_auth"] = true

-- Disable unused plugins on PW4 (preserves SSH, statistics, coverbrowser, calibre, opds, gestures, kosync, etc.)
if type(t["plugins_disabled"]) ~= "table" then
  t["plugins_disabled"] = {}
end
local unused = {
  "archiveviewer", "autodim", "autostandby", "autosuspend", "autoturn",
  "autowarmth", "externalkeyboard", "hello", "hotkeys", "httpinspector",
  "japanese", "keepalive", "movetoarchive", "newsdownloader",
  "perceptionexpander", "qrclipboard", "readtimer", "vocabbuilder", "wallabag",
}
for _, name in ipairs(unused) do
  t["plugins_disabled"][name] = true
end

local function serialize(val, indent)
  indent = indent or ""
  local tv = type(val)
  if tv == "nil" then return "nil"
  elseif tv == "boolean" then return val and "true" or "false"
  elseif tv == "number" then return tostring(val)
  elseif tv == "string" then return string.format("%q", val)
  elseif tv == "table" then
    local next_indent = indent .. "    "
    local keys = {}
    for k in pairs(val) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b)
      local ta, tb = type(a), type(b)
      if ta ~= tb then return ta < tb end
      return a < b
    end)
    if #keys == 0 then return "{}" end
    local parts = { "{\n" }
    for _, k in ipairs(keys) do
      local ks
      if type(k) == "number" then
        ks = "[" .. tostring(k) .. "]"
      else
        ks = "[" .. string.format("%q", tostring(k)) .. "]"
      end
      parts[#parts + 1] = next_indent .. ks .. " = " .. serialize(val[k], next_indent) .. ",\n"
    end
    parts[#parts + 1] = indent .. "}"
    return table.concat(parts)
  else
    return "nil"
  end
end

local tmp = path .. ".tmp"
local f, ferr = io.open(tmp, "wb")
if not f then
  io.stderr:write("Failed to open " .. tmp .. ": " .. tostring(ferr) .. "\n")
  os.exit(1)
end
f:write("-- we can read Lua syntax here!\nreturn " .. serialize(t, "") .. "\n")
f:close()
assert(os.rename(tmp, path))
LUAEOF

  # Write KOReader's real global defaults override file (defaults.custom.lua)
  cat << 'EOF' > "$CUSTOM_DEFAULTS"
-- PW4 Snappy UI global defaults (read by KOReader defaults.lua)
return {
    FOLLOW_LINK_TIMEOUT = 0,
    DELAY_CLEAR_HIGHLIGHT_S = 0.1,
}
EOF

  # Remove dead defaults.persistent.lua if present
  rm -f "$DEAD_PERSISTENT"
  echo "[+] Applied KOReader UI responsiveness settings to $SETTINGS and $CUSTOM_DEFAULTS."
}

revert_tune() {
  check_not_running
  if [ -f "$SETTINGS_BAK" ]; then
    mv "$SETTINGS_BAK" "$SETTINGS"
    echo "[+] Restored $SETTINGS from $SETTINGS_BAK."
  else
    echo "[!] No backup found at $SETTINGS_BAK."
  fi
  rm -f "$CUSTOM_DEFAULTS"
  echo "[+] Removed $CUSTOM_DEFAULTS."
}

show_status() {
  echo "backup_exists=$([ -f "$SETTINGS_BAK" ] && echo 1 || echo 0)"
  echo "defaults_custom=$([ -f "$CUSTOM_DEFAULTS" ] && echo 1 || echo 0)"
  if [ -f "$SETTINGS" ]; then
    grep -E 'flash_ui|avoid_flashing_ui|anti_alias_ui|cre_header_auto_refresh|ges_hold_interval_ms|pw4_snappy_ui' "$SETTINGS" || true
  fi
}

case "$ACTION" in
  apply) apply_tune; show_status ;;
  revert) revert_tune; show_status ;;
  status) show_status ;;
  *) echo "Usage: $0 <apply|revert|status> [--force]" >&2; exit 2 ;;
esac
