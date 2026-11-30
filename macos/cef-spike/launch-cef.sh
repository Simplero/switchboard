#!/bin/sh
# On the M4: start the CEF spike's QA copy (GSQC.app) hidden, with its own data, API file and ports.
#   [CEF_SWITCHES=a,b=c] [CEF_DEBUG_PORT=n] launch-cef.sh webkit|chrome [extension folder]
# Prints its API file, then "PID <pid>". Stop it by that PID (never by a pattern).
D=$HOME/switchboard-qa; C=$D/cefqa
ENGINE=${1:-chrome}
mkdir -p $C/projects $C/histhome
rm -f $C/api.json
open -g -j -n --stdout $C/stdout.log --stderr $C/stderr.log --env MallocNanoZone=0 --env SWITCHBOARD_BROWSER_ENGINE=$ENGINE --env SWITCHBOARD_CEF_EXTENSION=${2:-} --env SWITCHBOARD_CEF_SWITCHES=${CEF_SWITCHES:-} --env SWITCHBOARD_CEF_DEBUG_PORT=${CEF_DEBUG_PORT:-} --env SWITCHBOARD_QUIET=1 \
  --env SESSIONS_API_INFO=$C/api.json --env SWITCHBOARD_DATA=$C/data --env SWITCHBOARD_CLAUDE=$D/fakebin/claude \
  --env SWITCHBOARD_CLAUDE_APP=$D/fakeapp/claude-code-sessions --env SWITCHBOARD_REMOTE_PORT=4485 --env SWITCHBOARD_REMOTE_LOOPBACK=1 \
  --env SWITCHBOARD_REMOTE_SIMPLERO=http://127.0.0.1:8995 --env SWITCHBOARD_NO_SUMMARIES=1 --env SWITCHBOARD_HISTORY_HOME=$C/histhome \
  --env SWITCHBOARD_HISTORY_DELAY=2 --env SWITCHBOARD_AGENT_BIN=$D/agentbin --env SWITCHBOARD_AGENT_HOME=$D/agenthome \
  --env SWITCHBOARD_CLAUDE_PROJECTS=$C/projects $D/GSQC.app
for i in $(seq 1 60); do [ -s $C/api.json ] && break; sleep 0.5; done; sleep 1; cat $C/api.json; echo
echo "PID $(pgrep -f "$D/GSQC.app/Contents/MacOS/ghostty" | head -1)"
