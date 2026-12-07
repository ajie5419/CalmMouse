#!/bin/zsh
# Build, replace /Applications/mosE.app, relaunch, and report what the running app thinks.
set -euo pipefail
cd "$(dirname "$0")"

./build.sh "${1:-release}"

echo "▶ replacing /Applications/mosE.app"
pkill -x mosE 2>/dev/null || true
sleep 1
rm -rf /Applications/mosE.app
# Not cp -R: this repo is in iCloud Drive, which tags build/ with Finder and sync attributes after
# signing, and a copy that keeps them fails strict signature checks.
ditto --norsrc --noextattr build/mosE.app /Applications/mosE.app
open /Applications/mosE.app
sleep 3

echo
echo "▶ runtime status"
/Applications/mosE.app/Contents/MacOS/mosE --status || true
echo
if /Applications/mosE.app/Contents/MacOS/mosE --status 2>/dev/null | grep -q '"accessibilityTrusted" : false'; then
  cat <<'MSG'
⚠️  Accessibility access is NOT granted, so mosE can't see mouse events yet.
   System Settings → Privacy & Security → Accessibility → enable mosE.
   (If a stale "mosE" entry is already listed, remove it with “−” and add
   /Applications/mosE.app again — an old entry from an ad-hoc build won't match.)
MSG
fi
