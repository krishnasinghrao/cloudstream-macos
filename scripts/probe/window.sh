#!/usr/bin/env bash
# window.sh <dir with <label>/CloudStream.app> — does a window open after another version ran?
set -uo pipefail
dir="$1"
cat > "$RUNNER_TEMP/count.swift" <<'S'
import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
let mine = list.filter { ($0["kCGWindowOwnerName"] as? String) == "CloudStream" && ($0["kCGWindowLayer"] as? Int) == 0 }
print(mine.compactMap { entry -> String? in
    guard let b = entry["kCGWindowBounds"] as? [String: Double], b["Width"]! > 500 else { return nil }
    return "\(Int(b["Width"]!))x\(Int(b["Height"]!)) onscreen=\(entry["kCGWindowIsOnscreen"] as? Bool ?? false)"
}.joined(separator: ", "))
S
swiftc -O "$RUNNER_TEMP/count.swift" -o "$RUNNER_TEMP/count"
id=com.lagradost.CloudStreamMac
fresh() {
  pkill -9 -x CloudStream; sleep 2; pkill -f bin/java
  rm -rf "$HOME/Library/Application Support/CloudStream"* "$HOME/Library/Caches/CloudStreamMac" "$HOME/.cloudstream-macos" "$HOME/Library/Saved Application State/$id.savedState"
  defaults delete $id 2>/dev/null
  echo "PROBE == $1"
}
launch() { # version, how it is opened, how it ends
  if [[ "$2" == open ]]; then open -n "$dir/$1/CloudStream.app"; else "$dir/$1/CloudStream.app/Contents/MacOS/CloudStream" > /dev/null 2>&1 & fi
  sleep 9
  echo "PROBE   $1 by $2: windows [$("$RUNNER_TEMP/count")] running=$(pgrep -x CloudStream | wc -l | tr -d ' ')"
  if [[ "$3" == quit ]]; then osascript -e "tell application id \"$id\" to quit" 2>&1 | head -2; for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x CloudStream > /dev/null || break; sleep 1; done; fi
  pkill -9 -x CloudStream; sleep 2
  echo "PROBE     ended by $3, saved: $(ls "$HOME/Library/Saved Application State/$id.savedState" 2>/dev/null | tr '\n' ' ')"
}
fresh "flicker alone"; launch flicker open kill; launch flicker open kill; launch flicker open quit; launch flicker open quit
fresh "dec24 killed, then newer"; launch dec24 open kill; launch flicker open kill; launch flicker open kill
fresh "dec24 killed, then base"; launch dec24 open kill; launch base open kill; launch base open kill
fresh "dec24 quit, then newer"; launch dec24 open quit; launch flicker open quit
fresh "windows kept at quit"; defaults write $id NSQuitAlwaysKeepsWindows -bool true; launch dec24 open quit; launch flicker open quit; launch flicker open quit
fresh "as the probe does: dec24 killed"; launch dec24 direct kill; launch flicker direct kill; launch base direct kill
fresh "base killed, then flicker"; launch base open kill; launch flicker open kill
