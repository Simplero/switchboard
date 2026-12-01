#!/bin/sh
# On the M4: stop the Chrome engine QA copy by the PID launch-cef.sh wrote (checked: it must be GSQC.app).
C=$HOME/switchboard-qa/cefqa
P=$(cat $C/pid 2>/dev/null)
[ -n "$P" ] || { echo "no pid"; exit 0; }
ps -o command= -p $P | grep -q "switchboard-qa/GSQC.app/Contents/MacOS/ghostty" || { echo "PID $P is not GSQC"; exit 0; }
kill $P; for i in $(seq 1 40); do kill -0 $P 2>/dev/null || break; sleep 0.25; done
kill -0 $P 2>/dev/null && { kill -9 $P; echo "PID $P killed"; } || echo "PID $P stopped"
