#!/bin/sh
# Builds the CEF parts of the spike and puts them into a built Switchboard app:
#   cef-spike/build.sh <path to .app>
# Needs CEF in $CEF (default ~/code/cef/cef156) with libcef_dll_wrapper built (cmake, build/).
set -e
CEF=${CEF:-$HOME/code/cef/cef156}
APP=$1
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$HOME/code/cef/out}
mkdir -p "$OUT"
WRAP=$CEF/build/libcef_dll_wrapper/libcef_dll_wrapper.a
FLAGS="-std=c++20 -O2 -arch arm64 -mmacosx-version-min=13.0 -I$CEF -DNDEBUG"
clang++ $FLAGS -fobjc-arc -dynamiclib -install_name @rpath/libsbcef.dylib -o "$OUT/libsbcef.dylib" \
  "$HERE/sbcef.mm" "$WRAP" -framework Cocoa
clang++ $FLAGS -o "$OUT/helper" "$HERE/helper.cc" "$WRAP" -framework Cocoa
[ -n "$APP" ] || exit 0
FW=$APP/Contents/Frameworks
mkdir -p "$FW"
rm -rf "$FW/Chromium Embedded Framework.framework"
ditto "$CEF/Release/Chromium Embedded Framework.framework" "$FW/Chromium Embedded Framework.framework"
cp "$OUT/libsbcef.dylib" "$FW/"
BID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
for suffix in "" " (GPU)" " (Renderer)" " (Plugin)" " (Alerts)"; do
  NAME="Switchboard Helper$suffix"
  H="$FW/$NAME.app"
  rm -rf "$H"; mkdir -p "$H/Contents/MacOS"
  cp "$OUT/helper" "$H/Contents/MacOS/$NAME"
  ID=$(echo "$suffix" | tr -d ' ()' | tr 'A-Z' 'a-z')
  cat > "$H/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleDisplayName</key><string>$NAME</string>
<key>CFBundleExecutable</key><string>$NAME</string>
<key>CFBundleIdentifier</key><string>$BID.helper${ID:+.$ID}</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSEnvironment</key><dict><key>MallocNanoZone</key><string>0</string></dict>
<key>LSFileQuarantineEnabled</key><true/>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><string>1</string>
<key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict></plist>
PL
done
echo "CEF parts in $FW"
