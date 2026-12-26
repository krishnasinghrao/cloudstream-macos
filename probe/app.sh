#!/bin/bash
# app.sh <app> : drives the released app and reads the sidebar's icons off the screen.
set -uo pipefail
app="$1" id=com.lagradost.CloudStreamMac; mkdir -p shots; sw_vers -productVersion
defaults write $id onboardingComplete -bool true
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true'
open -n "$app"; sleep 9
se() { osascript -e "tell application \"System Events\" to tell process \"CloudStream\" to $1" 2>&1 | grep -v "^$" | head -2; }
front() { se 'set frontmost to true' > /dev/null; sleep 0.8; }
n=0
look() { n=$((n+1)); screencapture -x shots/$n.png; printf '%3d %-34s ' $n "$1"; python3 probe/look.py shots/$n.png "$(se 'get {position, size} of window 1')"; [ -n "${2:-}" ] && PICS="$PICS $n"; true; }
PICS=""
front; se 'set position of window 1 to {10, 40}'; se 'set size of window 1 to {1000, 640}'; sleep 1; look start p
for k in 2 3 4 5 6 1; do se "keystroke \"$k\" using command down"; sleep 0.8; look "command $k"; done
se 'keystroke "f" using command down'; sleep 1; look search
open -a Finder; sleep 1.5; look "Finder in front"; front; look "back from Finder"
open -a "Mission Control"; sleep 1.5; look "Mission Control" p; open -a "Mission Control"; sleep 1.2; front; look "back from Mission Control"
se 'keystroke "/" using command down'; sleep 1; look "shortcuts sheet"; se 'key code 53'; sleep 1; look "sheet closed"
se 'keystroke "," using command down'; sleep 1.5; look settings; se 'keystroke "w" using command down'; sleep 1; look "settings closed"
se 'keystroke "m" using command down'; sleep 2; open "$app"; sleep 2; front; look "back from the Dock"
se 'keystroke "f" using {control down, command down}'; sleep 3; look "full screen" p; se 'keystroke "f" using {control down, command down}'; sleep 3; front; look "after full screen"
se 'keystroke "n" using command down'; sleep 2; look "second window"; se 'keystroke "w" using command down'; sleep 1; look "second closed"
se 'set size of window 1 to {1000, 600}'; sleep 1; look "small" p
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false'; sleep 1.5; look light; osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true'; sleep 1.5; look dark
pmset displaysleepnow; sleep 4; caffeinate -u -t 2; sleep 1; front; look "after display sleep" p
for p in $PICS; do sips -Z 900 shots/$p.png --setProperty format jpeg --out shots/$p.jpg > /dev/null 2>&1; echo "JPG app $p $(base64 -i shots/$p.jpg | tr -d '\n')"; done
pkill -x CloudStream; true
