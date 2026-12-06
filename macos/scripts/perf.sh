#!/bin/bash
# Measures TokPulse resident memory (physical footprint of the whole process tree), CPU and
# panel-open latency. Uses the already-built dist/TokPulse.app. Results are printed, not invented.
set -euo pipefail
cd "$(dirname "$0")/.."
APP=dist/TokPulse.app/Contents/MacOS/TokPulse
pkill -x TokPulse 2>/dev/null || true; sleep 0.5
LOG=$(mktemp)
TOKPULSE_PERF=1 "$APP" >"$LOG" 2>&1 &
PID=$!
tree_footprint() { # sum phys_footprint (MB) of PID and all descendants
  local total=0
  for p in $PID $(pgrep -P $PID 2>/dev/null); do
    f=$(footprint -p $p 2>/dev/null | awk '/phys_footprint:/ {print $2, $3; exit}')
    v=$(echo "$f" | awk '{ if ($2=="KB") print $1/1024; else if ($2=="GB") print $1*1024; else print $1 }')
    total=$(echo "$total + ${v:-0}" | bc -l)
  done
  printf "%.1f" "$total"
}
cpu() { ps -o %cpu= -p $PID | tr -d ' '; }
sample() { echo "t=$1s  footprint=$(tree_footprint)MB  rss=$(( $(ps -o rss= -p $PID) / 1024 ))MB  cpu=$(cpu)%  children=$(pgrep -P $PID | wc -l | tr -d ' ')  [$2]"; }
sleep 15; sample 15 "idle after initial scan, panel hidden"
sleep 7;  sample 22 "panel open"
sleep 10; sample 32 "panel closed 2 s ago"
sleep 10; sample 42 "panel reopened"
sleep 8;  sample 50 "panel closed"
sleep 30; sample 80 "idle 30 s"
TIME_BEFORE=$(ps -o time= -p $PID | tr -d ' ')
sleep 60
TIME_AFTER=$(ps -o time= -p $PID | tr -d ' ')
echo "CPU time over 60 s idle: $TIME_BEFORE -> $TIME_AFTER"
grep TOKPULSE_PERF "$LOG" | sed 's/.*TOKPULSE_PERF/TOKPULSE_PERF/'
kill $PID
