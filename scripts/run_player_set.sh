#!/usr/bin/env bash
# The player test set on this Mac (docs/Maintenance.md, "Player test set"):
# generates the clips once, starts the test servers, plays everything through
# the app's player and prints the results.
#
# usage: run_player_set.sh [results.json]
# Env:
#   CS_PLAYER_SET_DIR      the clips (default /tmp/cs-player-set; made if missing)
#   CS_PLAYER_SET_DERIVED  DerivedData folder (default client/build/DerivedData)
#   CS_PLAYER_SET_TLS      folder with trusted.pem/.key and untrusted.pem/.key;
#                          the Mac must trust the first (skipped without)
#   CS_PLAYER_SET_SOUND    a loopback device to record, already the Mac's
#                          output (sound against picture isn't measured without)
#   CS_PLAYER_SET_OPTIONS  player options to try, "name=value name=value"
#   CS_PLAYER_SET_BUILD    extra build settings, as CI's "CODE_SIGNING_ALLOWED=NO"
# Needs what `make test-client` needs: the engine jar, the staged media and the
# generated Xcode project.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
tools="$repo/scripts/player-set"
clips="${CS_PLAYER_SET_DIR:-/tmp/cs-player-set}"
results="${1:-$repo/client/build/test-results/player-set.json}"
mkdir -p "$(dirname "$results")"
work="$(mktemp -d "${TMPDIR:-/tmp}/cs-player-set.XXXXXX")"
running=()
cleanup() {
    for process in ${running[@]+"${running[@]}"}; do kill "$process" 2>/dev/null || true; done
    rm -rf "$work"
}
trap cleanup EXIT

# The generator's last file: a run that stopped halfway starts again.
[[ -s "$clips/hls-counted/index.m3u8" ]] || "$tools/make_clips.sh" "$clips"

# Minutes of 4K, from the clip of a few seconds. Made here: a gigabyte is
# quicker to copy than to hand over.
if [[ ! -s "$clips/long-4k.mkv" ]]; then
    "$repo/client/Resources/Binaries/ffmpeg" -hide_banner -loglevel error -nostdin -y -stream_loop 42 \
        -i "$clips/h264-4k.mp4" -c copy "$clips/long-4k.part.mkv"
    mv "$clips/long-4k.part.mkv" "$clips/long-4k.mkv"
fi

tls=()
[[ -n "${CS_PLAYER_SET_TLS:-}" ]] && tls=(--tls "$CS_PLAYER_SET_TLS")
python3 -I "$tools/server.py" "$clips" ${tls[@]+"${tls[@]}"} >"$work/ports" &
running+=($!)
for _ in $(seq 1 300); do
    [[ -s "$work/ports" ]] && break
    kill -0 "${running[0]}" 2>/dev/null || break
    sleep 0.1
done
[[ -s "$work/ports" ]] || { echo "error: the test servers did not start" >&2; exit 1; }

xcode=(xcodebuild -project "$repo/client/CloudStreamMac.xcodeproj" -scheme CloudStreamMac
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "${CS_PLAYER_SET_DERIVED:-$repo/client/build/DerivedData}")
read -ra settings <<<"${CS_PLAYER_SET_BUILD:-}"
echo "==> Building the app and its tests"
"${xcode[@]}" build-for-testing ${settings[@]+"${settings[@]}"} >"$work/build.log" 2>&1 \
    || { grep -E "error:" "$work/build.log" | sort -u | head -30 >&2; tail -5 "$work/build.log" >&2; exit 1; }

sound=()
if [[ -n "${CS_PLAYER_SET_SOUND:-}" ]]; then
    swiftc -O "$tools/record_sound.swift" -o "$work/record_sound"
fi

play() { # log, tests...
    local log="$1" test selection=(); shift
    for test in "$@"; do selection+=("-only-testing:CloudStreamMacTests/PlayerSetTests/$test"); done
    TEST_RUNNER_CS_IN_MEMORY_DB=1 \
    TEST_RUNNER_CS_PLAYER_SET_PLAN="$tools/clips.json" \
    TEST_RUNNER_CS_PLAYER_SET_PORTS="$(cat "$work/ports")" \
    TEST_RUNNER_CS_PLAYER_SET_OPTIONS="${CS_PLAYER_SET_OPTIONS:-}" \
    "$repo/scripts/run_logged.sh" "$log" \
        "${xcode[@]}" test-without-building "${selection[@]}" \
        | grep -E "^PLAYERSET |^Test Case|error:|Executed|\*\* TEST" | cut -c1-300
}

echo "==> Clips, bad connections and encryption"
play "$work/set.log" testVersions testClosing testClips testBadConnections testChanges testReadAhead testPreviews testEncryption
# What the app decided while sources and qualities changed.
sed -n '/testChanges\]. started/,/testChanges\]. \(passed\|failed\)/p' "$work/set.log" \
    | grep -oE '^PLAYERSET .*|\{[^{}]*"event":"player\.[^{}]*\}' | cut -c1-300 | head -150 || true
echo "==> The first seconds"
if [[ -n "${CS_PLAYER_SET_SOUND:-}" ]]; then
    "$work/record_sound" record "$CS_PLAYER_SET_SOUND" "$work/sound" &
    running+=($!)
    sound=(--sound "$work/sound")
fi
play "$work/starts.log" testStarts

log="${results%.json}.log"
cat "$work/set.log" "$work/starts.log" >"$log"
python3 -I "$tools/report.py" collect "$log" ${sound[@]+"${sound[@]}"} >"$results"
# What the player itself complained about, most frequent first.
grep -hoE "\[mpv:(error|warn)[^]]*\].*" "$log" | sort | uniq -c | sort -rn | head -40 >"${results%.json}.messages.txt" || true
echo "Results: $results"
