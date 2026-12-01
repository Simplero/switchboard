#!/bin/sh
# Builds Switchboard's Chrome engine and puts it into a built app:
#   cef/build.sh <path to .app>
# Needs CEF in $CEF (default ~/code/cef/cef156) with libcef_dll_wrapper built (cmake, build/), and
# the 1Password extension, unpacked with its store key in its manifest, in $EXT (default ~/code/cef/ext/1password).
set -e
CEF=${CEF:-$HOME/code/cef/cef156}
EXT=${EXT:-$HOME/code/cef/ext/1password}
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
F="$FW/Chromium Embedded Framework.framework"
rm -rf "$F"
ditto "$CEF/Release/Chromium Embedded Framework.framework" "$F"
# English only: the other 200-odd languages are 50 MB, and the browser's own words are few.
find "$F/Resources" -maxdepth 1 -name "*.lproj" ! -name "en.lproj" -exec rm -rf {} +
cp "$OUT/libsbcef.dylib" "$FW/"
BID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
# CEF looks for "<app> Helper.app" and its twins, <app> being the app's executable name.
EXE=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$APP/Contents/Info.plist")
rm -rf "$FW"/*" Helper"*.app
for suffix in "" " (GPU)" " (Renderer)" " (Plugin)" " (Alerts)"; do
  NAME="$EXE Helper$suffix"
  H="$FW/$NAME.app"
  mkdir -p "$H/Contents/MacOS"
  cp "$OUT/helper" "$H/Contents/MacOS/$NAME"
  ID=$(echo "$suffix" | tr -d ' ()' | tr 'A-Z' 'a-z')
  cat > "$H/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleDisplayName</key><string>Switchboard Helper$suffix</string>
<key>CFBundleExecutable</key><string>$NAME</string>
<key>CFBundleIdentifier</key><string>$BID.helper${ID:+.$ID}</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>Switchboard Helper$suffix</string>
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
# CEF's allocator and macOS's nano malloc zone do not mix (cefsimple's Info.plist has this too).
/usr/libexec/PlistBuddy -c "Delete :LSEnvironment:MallocNanoZone" "$APP/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :LSEnvironment:MallocNanoZone string 0" "$APP/Contents/Info.plist"
# The 1Password extension, loaded when the Chrome engine starts.
if [ -d "$EXT" ]; then
  rm -rf "$APP/Contents/Resources/cef-extensions"
  mkdir -p "$APP/Contents/Resources/cef-extensions"
  ditto "$EXT" "$APP/Contents/Resources/cef-extensions/1password"
fi
echo "CEF parts in $FW"
