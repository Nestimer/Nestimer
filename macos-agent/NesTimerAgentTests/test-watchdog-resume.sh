#!/bin/bash
# Watchdog backstop: when the agent is gone, PIDs it left SIGSTOPped must be resumed.
# Usage: bash macos-agent/NesTimerAgentTests/test-watchdog-resume.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"; trap 'kill $SLEEPER 2>/dev/null; rm -rf "$WORK"' EXIT
fail=0
for script in "$DIR/Watchdog/watchdog.sh" "$DIR/NesTimerAgent/watchdog.sh"; do
    sleep 300 & SLEEPER=$!
    kill -STOP $SLEEPER
    printf '[{"pid":%d,"start":1},{"start":2,"pid":999999}]' $SLEEPER > "$WORK/frozen-pids.json"
    eval "$(sed -n '/^resume_frozen_apps()/,/^}/p' "$script")"; log() { :; }
    if ! declare -F resume_frozen_apps >/dev/null; then
        echo "FAIL: $script has no resume_frozen_apps"; fail=1; kill $SLEEPER; continue
    fi
    resume_frozen_apps "$WORK/frozen-pids.json" >/dev/null
    state=$(ps -o stat= -p $SLEEPER | tr -d ' ')
    if [[ "$state" == T* ]]; then echo "FAIL: $script left pid stopped ($state)"; fail=1
    else echo "PASS: $script resumed pid ($state)"; fi
    [ -f "$WORK/frozen-pids.json" ] && { echo "FAIL: $script kept the store"; fail=1; }
    kill $SLEEPER 2>/dev/null; unset -f resume_frozen_apps
done
exit $fail
