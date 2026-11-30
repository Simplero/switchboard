#!/bin/sh
# The CEF spike's QA copy (GSQC.app) on the garage M4, from this worktree's build. Never on Calvin's Mac.
#   qa_m4_cef.sh push          build → CEF parts → signed GSQC.app → M4 (with launch-cef.sh, cefqa.py, memtool)
#   qa_m4_cef.sh sh 'command'  run a command there
# On the M4: switchboard-qa/launch-cef.sh webkit|chrome  (prints "PID n"; stop it by that PID).
SP=$HOME/.config/switchboard-qa
HERE=$(cd "$(dirname "$0")" && pwd)
H=calvin@calvins-mbp-16-m4
S="ssh -o BatchMode=yes -o ConnectTimeout=8 $H"
OUT=$HOME/code/cef/out
case "$1" in
  push)
    set -e
    A=$OUT/GSQC.app
    rm -rf "$A"; ditto "$HERE/../build/ReleaseLocal/Ghostty.app" "$A"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.simplero.ghostty-sessions.qacef" "$A/Contents/Info.plist"
    clang -O2 -o "$A/Contents/MacOS/switchboard-holder" "$HERE/../switchboard-holder.c"
    echo "size before CEF: $(du -sk "$A" | cut -f1) KB"
    "$HERE/build.sh" "$A"
    # CEF's allocator (PartitionAlloc) and macOS's nano malloc zone do not mix: without this the app
    # crashes at random in Swift and SwiftUI after a renderer crash (cefsimple's Info.plist has it too).
    /usr/libexec/PlistBuddy -c "Add :LSEnvironment:MallocNanoZone string 0" "$A/Contents/Info.plist"
    IDENTITY=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')
    codesign --force --deep -s "$IDENTITY" --entitlements "$HERE/../GhosttyReleaseLocal.entitlements" "$A" >/dev/null 2>&1
    codesign --verify --deep --strict "$A" && echo "signature ok"
    echo "size after CEF: $(du -sk "$A" | cut -f1) KB"
    rsync -a --delete -e "ssh -o BatchMode=yes" "$A" $H:switchboard-qa/
    rsync -a -e "ssh -o BatchMode=yes" "$HERE/launch-cef.sh" "$HERE/cefqa.py" "$OUT/memtool" $H:switchboard-qa/
    $S 'chmod +x switchboard-qa/launch-cef.sh; xattr -cr switchboard-qa/GSQC.app; echo pushed' ;;
  sh) $S "$2" ;;
esac
