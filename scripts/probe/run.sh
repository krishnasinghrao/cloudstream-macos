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
if [[ "${CS_PROBE_MODE:-}" == first ]]; then
  out="$(mktemp)"; start first "$out" & sleep 1
  dir="$(mktemp -d)"
  for i in $(seq 1 22); do
    pid="$(pgrep -x CloudStream | head -1)"; [[ -n "$pid" ]] || { sleep 1; continue; }
    echo "T$i $(ps -o time=,rss= -p "$pid") java: $(ps -axo time=,args= | grep 'bin/java' | grep -v 'grep\|sandbox-exec -p' | awk '{print $1}' | tr '\n' ' ')"
    sudo sample "$pid" 3 5 -mayDie -file "$dir/$(printf %02d $i).txt" > /dev/null 2>&1; sleep 1
  done
  sudo chmod -R a+r "$dir"
  echo "#### first 20 s"; python3 scripts/probe/allthreads.py "$dir"/0[1-5].txt
  echo "#### 20 to 90 s"; python3 scripts/probe/allthreads.py "$dir"/0[6-9].txt "$dir"/1*.txt "$dir"/2*.txt
  engine="$(pgrep -f 'bin/java' | while read p; do ps -o args= -p $p | grep -q -- '--worker' || echo $p; done | head -1)"
  jcmd="$(ls -d /Users/runner/hostedtoolcache/Java_*/17*/arm64/Contents/Home/bin/jcmd /Library/Java/JavaVirtualMachines/*17*/Contents/Home/bin/jcmd 2>/dev/null | head -1)"
  echo "engine=$engine jcmd=$jcmd"
  sudo -u runner "$jcmd" "$engine" Thread.print > a.txt 2>&1; sleep 60; "$jcmd" "$engine" Thread.print > b.txt 2>&1
  python3 - <<'P'
import re
def read(p):
    d={}
    for l in open(p,errors='replace'):
        m=re.match(r'"(.+?)".*?cpu=([\d.]+)ms',l)
        if m: d[m[1]]=float(m[2])
    return d
a,b=read('a.txt'),read('b.txt'); print('engine threads', len(b)); print(open('b.txt').read()[:300] if not b else '')
for n,c in sorted(b.items(),key=lambda x:-(x[1]-a.get(x[0],0)))[:30]: print(f"  {n[:60]:60} total={c:8.1f}ms in60s={c-a.get(n,0):7.2f}ms")
P
  sudo spindump >/dev/null 2>&1 & true
  sudo powermetrics --samplers tasks --show-process-wait-times -n 1 -i 10000 2>/dev/null | grep -i "name\|java\|cloudstream" | head -12
  sudo sample "$engine" 10 1 -mayDie -file "$dir/engine.txt" > /dev/null 2>&1; sudo chmod a+r "$dir/engine.txt"; python3 scripts/probe/allthreads.py "$dir/engine.txt" | head -60
  sleep 20; grep PROBE "$out"; pkill -9 -x CloudStream; exit 0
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
