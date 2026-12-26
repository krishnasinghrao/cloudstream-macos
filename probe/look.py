"""look.py <screenshot> <x, y, w, h>: a mark for each icon band down the sidebar's first 45 points."""
import sys, re
from PIL import Image
im = Image.open(sys.argv[1]).convert('RGB')
v = [int(float(t)) for t in re.findall(r'-?\d+', sys.argv[2])]
if len(v) != 4: print('no window', sys.argv[2]); sys.exit()
import subprocess
pts = re.search(r'(\d+), (\d+)$', subprocess.run(['osascript', '-e', 'tell application "Finder" to get bounds of window of desktop'], capture_output=True, text=True).stdout.strip())
k = im.width / int(pts[1]) if pts else 1
x, y, w, h = v
def band(a, b, test):
    c = im.crop((int((x + a) * k), int((y + 52) * k), int((x + b) * k), int((y + h - 70) * k)))
    px = c.load(); rows = [any(test(px[i, j]) for i in range(c.width)) for j in range(c.height)]
    n, was = 0, False
    gap = 0
    for r in rows:
        if r: n += not was; was = True; gap = 0
        else:
            gap += 1
            if gap > 4 * k: was = False
    return n
print('blue icons', band(12, 42, lambda p: p[2] - p[0] > 60), ' faint', band(12, 42, lambda p: p[2] - p[0] > 14), ' any mark', band(12, 42, lambda p: max(p) - 45 > 30), ' text rows', band(60, 110, lambda p: max(p) > 130 or min(p) < 20))
