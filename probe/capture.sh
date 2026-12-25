#!/bin/bash
# capture.sh <app> <out dir> <name> <seconds> [KEY=VALUE ...] — records the screen through one launch.
set -uo pipefail
app="$1" out="$2" name="$3" seconds="$4"; shift 4
mkdir -p "$out"
envs=(); for pair in "$@"; do envs+=(--env "$pair"); done
screencapture -v -x -V "$seconds" "$out/$name.mov" > "$out/$name.rec" 2>&1 &
rec=$!
sleep 2.5
date +%s.%N > "$out/$name.t0"
open -n "$app" --stdout "$out/$name.trace" --stderr "$out/$name.err" --env CS_PROBE_TRACE=1 --env CS_PROBE_FAKE=1 ${envs[@]+"${envs[@]}"}
wait $rec
pkill -TERM -x CloudStream; sleep 4; pkill -KILL -x CloudStream; pkill -KILL -f daemon.jar
ls -la "$out/$name".*
cat "$out/$name.rec"
true
