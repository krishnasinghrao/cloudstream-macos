#!/bin/bash
# scenes.sh <app> <out> — opens the app in many situations.
set -uo pipefail
app="$1" out="$2" id=com.lagradost.CloudStreamMac
support=~/Library/Application\ Support
widths() { defaults read $id 2>/dev/null | grep -A3 -i "NSSplitView\|tabb" | tr -d '\n '; echo; }
go() { probe/capture.sh "$app" "$out" "$@" > /dev/null; echo "after $1: $(widths)"; }
defaults write com.apple.universalaccess reduceMotion -bool false; defaults write com.apple.Accessibility ReduceMotionEnabled -int 0; defaults read com.apple.universalaccess | grep -i reduce
go fresh 9
go again 9
python3 - <<'P'
import subprocess, plistlib
raw = subprocess.run(['defaults', 'export', 'com.lagradost.CloudStreamMac', '-'], capture_output=True).stdout
d = plistlib.loads(raw)
for k, v in list(d.items()):
    if k.startswith('NSSplitView Subview Frames'):
        print('was', k, v); d[k] = [x.replace('240.0', '140.0').replace('238.0', '148.0').replace('230.0', '140.0').replace('248.0', '148.0') for x in v] if isinstance(v, list) else v
        print('now', d[k])
subprocess.run(['defaults', 'import', 'com.lagradost.CloudStreamMac', '-'], input=plistlib.dumps(d))
P
go narrow 9
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true' && echo dark set
go dark 9
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false'
[ "${ONLY_BEFORE:-0}" = 1 ] && exit 0
go tabon 9 CS_PROBE_TABBAR=1
go tabs 9
go taboff 9 CS_PROBE_TABBAR=1
mv ~/Library/Caches/CloudStreamMac/images /tmp/images; go noart 11
rm -rf ~/Library/Caches/CloudStreamMac/images; mv /tmp/images ~/Library/Caches/CloudStreamMac/images
defaults write $id requireUnlock -bool true; go locked 8; defaults delete $id requireUnlock
ls "$support" "$support/CloudStream" 2>/dev/null | head -30
CS_PROBE_SEED=2000 CS_PROBE_FROM=400 "$app/Contents/MacOS/CloudStream" 2>&1 | tail -1
go large 12
rm -rf "$support"/CloudStreamMac.store* "$support"/default.store* "$support"/CloudStream "$support"/CloudStreamMac*
defaults delete $id; defaults write $id onboardingComplete -bool true
go empty 9
go empty2 9
defaults delete $id onboardingComplete; go onboarding 8
true
