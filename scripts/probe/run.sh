#!/usr/bin/env bash
# run.sh <App.app> <label> <titles> [samples dir] — seeds a library, then measures one launch.
set -uo pipefail
app="$1"; label="$2"; titles="$3"; samples="${4:-}"
bin="$app/Contents/MacOS/CloudStream"
repo="$(cd "$(dirname "$0")/../.." && pwd)"
pkill -x CloudStream; sleep 1
# Opened as the Finder does: started from the shell, a window sometimes never opens.
start() { # mode, output
  local vars=(); for name in $(compgen -e CS_PROBE_); do vars+=(--env "$name=${!name}"); done
  open -n -W --stdout "$2" --stderr "$2" --env "CS_PROBE=$1" "${vars[@]}" "$app"
}
rm -rf "$HOME/Library/Application Support/CloudStream"* "$HOME/Library/Caches/CloudStreamMac" "$HOME/.cloudstream-macos"
defaults delete com.lagradost.CloudStreamMac 2>/dev/null
export CS_PROBE_TITLES="$titles" CS_PROBE_LABEL="$label" CS_PROBE_EXTENSIONS="$repo/engine/src/test/resources/extensions"
CS_PROBE=seed "$bin" 2>&1 | grep PROBE
ls -la "$HOME/Library/Application Support/" | grep -i cloudstream
if [[ "${CS_PROBE_MODE:-}" == launch ]]; then
  one() { ( sleep 120; pkill -9 -x CloudStream ) & local k=$!; local out; out="$(mktemp)"; start "$1" "$out"; grep PROBE "$out"; kill $k 2>/dev/null; sleep 6; pkill -f bin/java; sleep 1; }
  one install
  for launch in 1 2 3 4; do echo "---- launch $launch"; one launch; done
  exit 0
fi
log="$(mktemp)"
if [[ -n "$samples" ]]; then mkdir -p "$samples"; export CS_PROBE_SAMPLE="$samples"; fi
start "${CS_PROBE_MODE:-run}" "$log" &
pid=$!
if [[ "$titles" == 500 && "$label" == *1 ]]; then (sleep 14; screencapture -x "$RUNNER_TEMP/shot.png") & fi
( sleep 1500; pkill -9 -x CloudStream ) & killer=$!
wait $pid; echo "exit $?"
kill $killer 2>/dev/null
grep PROBE "$log" || tail -40 "$log"
ls -la "$HOME/Library/Application Support/" | grep -i store
