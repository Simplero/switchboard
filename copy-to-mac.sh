#!/bin/bash
# Copy the installed Switchboard to another Mac of yours (install-sessions-app.sh starts it in the
# background), so its corner badge offers the update there too. A Mac that sleeps or is away gets it
# when it is back: it tries every 5 minutes for a day. It copies the build installed at that moment,
# so one waiting copy per Mac is enough (a second one leaves at once).
# (Calvin, 2026-12-15: the MacBook Air offered no update; 2026-12-17: it was still on b264, asleep
# at each install.)
H="$1"
[ -n "$H" ] || exit 1
LOG="$HOME/.config/session-inbox/copies.log"
PIDF="$HOME/.config/session-inbox/copy-$H.pid"
if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then exit 0; fi
echo $$ > "$PIDF"
trap 'rm -f "$PIDF"' EXIT
said=""
for _ in $(seq 1 288); do
  if ssh -o BatchMode=yes -o ConnectTimeout=8 "$H" true >/dev/null 2>&1; then
    V=$(defaults read /Applications/Switchboard.app/Contents/Info CFBundleVersion 2>/dev/null)
    if timeout 900 rsync -a --delete /Applications/Switchboard.app/ "$H:/Applications/Switchboard.app.new/" >/dev/null 2>&1 \
      && ssh -o BatchMode=yes -o ConnectTimeout=8 "$H" 'rm -rf /Applications/Switchboard.app.old; mv /Applications/Switchboard.app /Applications/Switchboard.app.old && mv /Applications/Switchboard.app.new /Applications/Switchboard.app && rm -rf /Applications/Switchboard.app.old; /Applications/Switchboard.app/Contents/MacOS/switchboard-holder >/dev/null 2>&1; true' >/dev/null 2>&1; then
      echo "$(date '+%F %T') copied b$V to $H" >> "$LOG"
      exit 0
    fi
  elif [ -z "$said" ]; then
    echo "$(date '+%F %T') $H does not answer (asleep or away): trying every 5 minutes" >> "$LOG"
    said=1
  fi
  sleep 300
done
echo "$(date '+%F %T') gave up on $H after a day" >> "$LOG"
