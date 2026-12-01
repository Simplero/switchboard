#!/bin/sh
# Build this worktree (holding the build lock only while xcodebuild runs), push GSQC.app to the M4, start it there.
set -e
cd "$(dirname "$0")/.."
until mkdir ~/.cache/sb-build.lock 2>/dev/null; do sleep 10; done
env -i HOME=$HOME PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin xcodebuild -project Ghostty.xcodeproj -scheme Ghostty -configuration ReleaseLocal SYMROOT=$PWD/build ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build > ~/code/cef/build-dev.log 2>&1 || { rmdir ~/.cache/sb-build.lock; grep -E "^/.*error:" ~/code/cef/build-dev.log | sort -u | head -20; exit 1; }
rmdir ~/.cache/sb-build.lock
ssh -o BatchMode=yes calvin@calvins-mbp-16-m4 'switchboard-qa/stop-cef.sh' || true
cef/qa_m4_cef.sh push | tail -2
rsync -a cef/stop-cef.sh cef/browserqa_cef.py calvin@calvins-mbp-16-m4:switchboard-qa/
ssh -o BatchMode=yes calvin@calvins-mbp-16-m4 'chmod +x switchboard-qa/stop-cef.sh; switchboard-qa/launch-cef.sh | tail -1'
