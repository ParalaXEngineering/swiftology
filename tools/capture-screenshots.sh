#!/bin/bash
# Website screenshots of the app in demo mode (website/swiftology/img/SCREENSHOTS.md), taken by the owner.
#
# Usage:  tools/capture-screenshots.sh [output-dir]      (default: tools/captures, git-ignored)
#   SWIFTOLOGY_CAPTURE_LANG=en|fr   interface language of the shots (default en)
#   SWIFTOLOGY_CAPTURE_ONLY=a,b     only those shots (names below, without extension)
#
# It builds the Debug app and runs it in demo mode (-SwiftologyDemo, Swiftology/Demo.swift): a made-up folder in
# /Users/Shared/Swiftology Demo backed up into an in-memory NAS; your settings, Keychain and NAS are never used.
# It quits the installed Swiftology first (same bundle id; your backup resumes when it relaunches at the end), then
# for each shot opens the window, sizes it to 1280x733 pt, tells you what to set up and waits for Return. The
# capture is the window's screen region at 2x, resized to 1728x990 (the website's size, as Swiftium's), plus a
# .webp when cwebp is installed.
# Needs, for the terminal app: Accessibility (window position and size) and Screen Recording (screencapture).
set -euo pipefail

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$REPO_ROOT/tools/captures}"
LANG_CODE="${SWIFTOLOGY_CAPTURE_LANG:-en}"
INSTALLED="${SWIFTOLOGY_APP:-/Applications/Swiftology.app}"
BUILD="$REPO_ROOT/tools/captures/.build"
APP="$BUILD/Build/Products/Debug/Swiftology.app"
mkdir -p "$OUT"

wanted() { [ -z "${SWIFTOLOGY_CAPTURE_ONLY:-}" ] || [[ ",$SWIFTOLOGY_CAPTURE_ONLY," == *",$1,"* ]]; }

# ax <window> <statement>: runs `statement` on `w`, a window of Swiftology in System Events. Windows: the front
# standard window, never the menu bar panel (it cannot be moved or sized).
WINDOW='first window whose subrole is "AXStandardWindow"'
ax() {
  osascript -e 'tell application "System Events"' -e 'tell process "Swiftology"' -e "set w to $1" -e "$2" \
    -e 'end tell' -e 'end tell'
}

# Sizes the front Swiftology window to the website's aspect (1280x733 pt = 1728x990 after the 2x resize).
size_window() {
  { ax "$WINDOW" 'set position of w to {80, 80}' && ax "$WINDOW" 'set size of w to {1280, 733}'; } >/dev/null \
    || echo "    could not size the window: size it by hand"
}

# capture <name> [--menu]: the front window (or the menu bar panel) to <name>.png.
capture() {
  local name="$1" mode="${2:-}" png="$OUT/$1.png"
  if [ "$mode" != "--menu" ]; then
    # Above the terminal: the capture is a screen region.
    osascript -e 'tell application "System Events" to set frontmost of process "Swiftology" to true' >/dev/null
    sleep 1
  fi
  # Accessibility, not CGWindowList (which does not list Swiftology's windows): x,y,w,h, top-left origin, points.
  # A sheet is part of its window. The menu bar panel: the app's first window while it is open.
  local r target="$WINDOW"
  [ "$mode" = "--menu" ] && target='window 1'
  r="$(ax "$target" 'get {position, size} of w' 2>/dev/null | tr -d ' ')" || true
  if [ -z "$r" ]; then
    echo "    $name: no Swiftology window found, the whole screen is captured: crop it"
    screencapture -x "$png"
  else
    screencapture -x -R "$r" "$png"
    [ "$mode" = "--menu" ] || sips --resampleWidth 1728 "$png" >/dev/null
  fi
  command -v cwebp >/dev/null && cwebp -quiet -q 90 "$png" -o "$OUT/$name.webp"
  echo "    $name: $(sips -g pixelWidth -g pixelHeight "$png" | awk '/pixel/{printf "%s ", $2}')"
}

# shot <name> <url or ""> <what to set up>
shot() {
  local name="$1" url="$2" setup="$3"; shift 3
  wanted "$name" || return 0
  # -a: the demo app gets the URL, not the installed one.
  [ -n "$url" ] && open -a "$APP" "$url" && sleep 2 && size_window
  read -r -p "==> $name: $setup. Return to capture. " _
  capture "$name" "$@"
}

# On exit, even after an error: quit the demo, relaunch the installed app (its backup is paused until then).
restore_installed() {
  echo "==> Quitting the demo, relaunching the installed Swiftology"
  osascript -e 'quit app "Swiftology"' 2>/dev/null || true
  while pgrep -x Swiftology >/dev/null; do sleep 0.5; done
  open -a "$INSTALLED"
}

echo "==> Building the demo app (Debug)"
xcodebuild -project "$REPO_ROOT/Swiftology.xcodeproj" -scheme Swiftology -configuration Debug \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$BUILD" -quiet build CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO

echo "==> Quitting Swiftology, launching the demo in '$LANG_CODE'"
osascript -e 'quit app "Swiftology"' 2>/dev/null || true
while pgrep -x Swiftology >/dev/null; do sleep 0.5; done
trap restore_installed EXIT
# -ApplePersistenceIgnoreState: no window restored from an earlier session (the bundle id is the installed app's).
open -a "$APP" --args -SwiftologyDemo -ApplePersistenceIgnoreState YES -AppleLanguages "($LANG_CODE)"
sleep 3
pgrep -x Swiftology >/dev/null || { echo "The demo app did not start: $APP"; exit 1; }

if wanted mac-01-menu; then
  # The panel closes when another app is clicked, so it is opened after Return, then captured.
  read -r -p "==> mac-01-menu: press Return, then click the Swiftology icon in the menu bar within 5 s. " _
  for i in 5 4 3 2 1; do printf "%s " "$i"; sleep 1; done; echo
  capture mac-01-menu --menu
  osascript -e 'tell application "System Events" to key code 53' >/dev/null || true  # Escape closes the panel
fi
NOTES="swiftology://restore?job=documents&path=Notes/Meeting%20notes.md"
shot mac-02-backups "swiftology://window/backups" "nothing to do (Overview tab, up to date)"
shot mac-03-rules "swiftology://window/backups" "click the Rules tab, then Analyze, and scroll so the iCloud section shows"
shot mac-04-restore "$NOTES" "nothing to do (Meeting notes.md selected, its four versions on the right)"
shot mac-05-versions-compare "$NOTES" "select the third version on the right, then Compare with Current Version"

echo "==> Done: $OUT. Copy the .webp files to website/swiftology/img/."
