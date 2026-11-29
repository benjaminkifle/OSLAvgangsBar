#!/bin/bash
# Builds OSLAvgangsBar.app, installs it in /Applications and starts it.
set -e
cd "$(dirname "$0")"
APP=OSLAvgangsBar.app
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp assets/AppIcon.icns $APP/Contents/Resources/

macos=$(sw_vers -productVersion)
if [ "${macos%%.*}" -lt 15 ]; then
  echo "OSLAvgangsBar needs macOS 15 or later (this Mac has $macos)." >&2
  exit 1
fi
swiftc -O -parse-as-library -target "$(uname -m)-apple-macos$macos" OSLAvgangsBar.swift -o $APP/Contents/MacOS/OSLAvgangsBar

cat > $APP/Contents/Info.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>OSLAvgangsBar</string>
  <key>CFBundleIdentifier</key><string>local.benjamin.oslavgangsbar</string>
  <key>CFBundleName</key><string>OSLAvgangsBar</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
# Record the source folder for the Update button.
/usr/libexec/PlistBuddy -c "Add :OSLAvgangsBarSource string $(pwd)" $APP/Contents/Info.plist
# Ad-hoc sign with the hardened runtime.
codesign --force --options runtime --sign - $APP
echo "Built $(pwd)/$APP"

# Quit the running copy (-a also matches this script's parent) and wait for it to exit.
pkill -a -x OSLAvgangsBar || true
while pgrep -a -x OSLAvgangsBar >/dev/null; do sleep 0.2; done
rm -rf /Applications/$APP
cp -R $APP /Applications/
open /Applications/$APP
echo "Installed and started /Applications/$APP"
