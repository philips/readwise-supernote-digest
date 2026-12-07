#!/usr/bin/env bash
# Build + install the plugin's .snplg onto the Supernote over adb (Wi-Fi/USB), fully automated.
#
# Usage:
#   scripts/snplg-deploy.sh [plugin-dir] [--no-build]
#
# Defaults to "plugin" (this repo is expected to keep the RN plugin project
# under ./plugin — adjust PLUGIN_DIR below if the layout changes).
#
# Env:
#   SNPLG_DEVICE  device serial (default: 100.103.149.40:5555)
#
# How install works (no root needed):
#   1. adb push the .snplg to /storage/emulated/0/MyStyle/ (world-writable)
#   2. deep-link the Settings plugin page:
#        am start -n com.ratta.settings/.SettingsActivity \
#                 -a com.ratta.settings.application.PluginManagerFragment
#   3. tap: "Add Plugin" (or "Choose Installation Package" / "Select Plugin Package") -> the .snplg file -> "Install"
#      (uiautomator dump + XML parsing finds coordinates each time). The picker is a paginated
#      grid ("1 / 2" indicator); we page forward via the arrow right of the indicator until the
#      target .snplg is visible.
#   4. wait for "PluginInstallManager: Install Success" in logcat
#
# Re-installing over an existing plugin with the same pluginID is an
# in-place upgrade (moveDirectory + DB insert) — no uninstall needed.
#
# NOTE: reinstalling via Settings reads from MyStyle/Plugins/<name>.snplg,
# NOT the copy in MyStyle/ root — see skill SKILL.md gotcha #39. This script
# always drives a fresh "Add Plugin" flow, so it is safe either way.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVICE="${SNPLG_DEVICE:-100.103.149.40:5555}"
MYSTYLE="/storage/emulated/0/MyStyle"

PLUGIN_DIR="plugin"
NO_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --no-build) NO_BUILD=1 ;;
    -*) echo "unknown flag: $arg" >&2; exit 2 ;;
    *) PLUGIN_DIR="$arg" ;;
  esac
done

[ -d "$REPO_ROOT/$PLUGIN_DIR" ] || { echo "no such plugin directory: $PLUGIN_DIR" >&2; exit 1; }
cd "$REPO_ROOT/$PLUGIN_DIR"

step() { printf '\n==> %s\n' "$*"; }
adb() { command adb -s "$DEVICE" "$@"; }

# --- preflight ---------------------------------------------------------
adb devices | awk -v d="$DEVICE" '$1==d && $2=="device"' || adb connect "$DEVICE" >/dev/null
adb get-state >/dev/null

# --- build -------------------------------------------------------------
if [ "$NO_BUILD" = 0 ]; then
  step "building $PLUGIN_DIR"
  # Same scheme as the release workflow (docs/RELEASING.md): versionCode = commit count, so a local
  # build installs over a CI build of the same or an older commit. Override with the env vars.
  if git rev-parse --git-dir >/dev/null 2>&1; then
    export PLUGIN_VERSION_CODE="${PLUGIN_VERSION_CODE:-$(git rev-list --count HEAD)}"
    export PLUGIN_VERSION_NAME="${PLUGIN_VERSION_NAME:-local-$(git rev-parse --short=7 HEAD)}"
  fi
  if [ -x ./buildPlugin.sh ]; then
    ./buildPlugin.sh >/dev/null
  else
    npm run build:snplg >/dev/null
  fi
fi
SNPLG="$(ls -1 build/outputs/*.snplg 2>/dev/null | head -1)"
[ -n "$SNPLG" ] || { echo "no .snplg in build/outputs/ (run without --no-build?)" >&2; exit 1; }
NAME="$(basename "$SNPLG")"
step "installing $NAME (device $DEVICE)"

# --- UI helpers ----------------------------------------------------------
UIXML="/tmp/snplg-ui-$$.xml"
trap 'adb shell rm -f /sdcard/_ui.xml >/dev/null 2>&1 || true' EXIT

ui_dump() {
  local i
  for i in 1 2 3 4; do
    adb shell input keyevent 224 >/dev/null   # wake / keep awake
    sleep 0.7
    if adb shell uiautomator dump /sdcard/_ui.xml >/dev/null 2>&1 \
       && adb pull /sdcard/_ui.xml "$UIXML" >/dev/null 2>&1 \
       && [ -s "$UIXML" ]; then
      return 0
    fi
    sleep 1
  done
  echo "uiautomator dump failed (screen asleep or mid-transition?)" >&2
  return 1
}

# True if the current dump has a node whose text equals the label.
ui_has_text() {
  python3 - "$UIXML" "$1" <<'EOF'
import re, sys
xml, target = open(sys.argv[1]).read(), sys.argv[2]
for node in re.findall(r'<node [^>]*?/?>', xml):
    m = re.search(r'text="([^"]*)"', node)
    if m and m.group(1) == target:
        sys.exit(0)
sys.exit(1)
EOF
}

# Turn the picker to the next page: find the "N / M" page indicator, then tap the
# nearest clickable node on the same row to its right (the next-page arrow). The
# firmware renders it as two arrows (next, last); we take the closer one. Fails
# (non-zero, no tap) when there is no indicator or no arrow to its right, i.e.
# the last page or an unexpected layout.
ui_next_page() {
  local pt
  pt=$(python3 - "$UIXML" <<'EOF'
import re, sys
xml = open(sys.argv[1]).read()
nodes = []
for node in re.findall(r'<node [^>]*?/?>', xml):
    b = re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', node)
    if not b:
        continue
    t = re.search(r'text="([^"]*)"', node)
    c = re.search(r'clickable="([^"]*)"', node)
    nodes.append((t.group(1) if t else '', c.group(1) if c else 'false', *map(int, b.groups())))
ind = next((n for n in nodes if re.fullmatch(r'\d+[\s\xa0]*/[\s\xa0]*\d+', n[0])), None)
if ind is None:
    sys.exit(1)
_, _, ix1, iy1, ix2, iy2 = ind
icy = (iy1 + iy2) // 2
cands = [n for n in nodes if n[1] == 'true' and n[3] < icy < n[5] and n[2] >= ix2]
if not cands:
    sys.exit(1)
n = min(cands, key=lambda n: n[2])
print((n[2] + n[4]) // 2, (n[3] + n[5]) // 2)
EOF
  ) || return 1
  set -- $pt
  adb shell input tap "$1" "$2"
  sleep 1.5
}

# Tap the first visible node whose text equals any supplied label. Firmware has
# renamed "Add Plugin" to "Choose Installation Package" on some versions, and to
# "Select Plugin Package" on the firmware with the unified plugin coordinate system.
ui_tap_text() {
  local text pt
  for text in "$@"; do
    pt=$(python3 - "$UIXML" "$text" <<'EOF'
import re, sys
xml, target = open(sys.argv[1]).read(), sys.argv[2]
for node in re.findall(r'<node [^>]*?/?>', xml):
    m = re.search(r'text="([^"]*)"', node)
    if not m or m.group(1) != target:
        continue
    b = re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', node)
    if b:
        x1, y1, x2, y2 = map(int, b.groups())
        print((x1 + x2) // 2, (y1 + y2) // 2)
        sys.exit(0)
sys.exit(1)
EOF
    ) || continue
    set -- $pt
    adb shell input tap "$1" "$2"
    sleep 2.5
    return 0
  done
  echo "UI node not found: $*" >&2
  return 1
}

# --- 1. push -------------------------------------------------------------
step "pushing to $MYSTYLE"
adb push "$SNPLG" "$MYSTYLE/$NAME" >/dev/null

# --- 2. open plugin manager ----------------------------------------------
step "opening Settings -> Plugins"
adb logcat -c 2>/dev/null || true
adb shell am start -n com.ratta.settings/.SettingsActivity \
  -a com.ratta.settings.application.PluginManagerFragment >/dev/null
sleep 3

# --- 3. tap: Add Plugin -> file -> Install --------------------------------
step "tap: Add Plugin / Choose Installation Package / Select Plugin Package"
ui_dump
ui_tap_text "Add Plugin" "Choose Installation Package" "Select Plugin Package"

step "tap: $NAME (paging through the picker if needed)"
ui_dump
paged=0
for i in $(seq 1 12); do
  if ui_has_text "$NAME"; then
    ui_tap_text "$NAME"
    paged=1
    break
  fi
  # Can't advance any further (last page): the file isn't in this folder.
  ui_next_page || break
  ui_dump
done
[ "$paged" = 1 ] || { echo "$NAME not found on any picker page" >&2; exit 1; }

step "tap: Install"
ui_dump
ui_tap_text "Install"

# --- 4. wait for result ----------------------------------------------------
step "waiting for install result"
for i in $(seq 1 30); do
  LOG="$(adb logcat -d 2>/dev/null | grep -E 'PluginInstallManager|startInstallTask' | tail -20)"
  if echo "$LOG" | grep -q "Install Success"; then
    adb shell input keyevent 3 >/dev/null   # HOME - leave settings
    step "INSTALL OK"
    echo "$LOG" | tail -5
    exit 0
  fi
  if echo "$LOG" | grep -qiE "fail|exception|error"; then
    echo "install FAILED:" >&2
    echo "$LOG" >&2
    exit 1
  fi
  sleep 1
done
echo "timed out waiting for install result; check: scripts/snplg-logs.sh --capture" >&2
exit 1
