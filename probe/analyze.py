"""analyze.py <dir> <name>: what changed on screen, frame by frame, plus a contact sheet as base64."""
import sys, subprocess, json, re, io, base64, pathlib
import numpy as np
from PIL import Image, ImageDraw
d, name = pathlib.Path(sys.argv[1]), sys.argv[2]
mov = d / f'{name}.mov'
trace = (d / f'{name}.trace').read_text(errors='replace') if (d / f'{name}.trace').exists() else ''
info = json.loads(subprocess.run(['ffprobe', '-v', 'error', '-select_streams', 'v', '-show_entries', 'frame=pts_time:stream=width,height,avg_frame_rate', '-of', 'json', str(mov)], capture_output=True, text=True).stdout)
W, H = info['streams'][0]['width'], info['streams'][0]['height']
times = [float(f['pts_time']) for f in info['frames'] if 'pts_time' in f]
print(f'{name}: {W}x{H}, {len(times)} frames, {times[-1] if times else 0:.2f} s')
m = re.search(r'w\d+\.frame = (-?\d+),(-?\d+) (\d+)x(\d+) .*screen=(-?\d+),(-?\d+) (\d+)x(\d+)', trace)
if not m: print('NO WINDOW IN TRACE'); fx, fy, fw, fh, sw, sh = 0, 0, W, H, W, H
else:
    fx, fy, fw, fh = map(int, m.groups()[:4]); sw, sh = int(m[7]), int(m[8])
k = W / sw
x0, y0, x1, y1 = int(fx * k), int((sh - fy - fh) * k), int((fx + fw) * k), int((sh - fy) * k)
print('window', (x0, y0, x1, y1), 'scale', k)
raw = subprocess.Popen(['ffmpeg', '-v', 'error', '-i', str(mov), '-fps_mode', 'passthrough', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'], stdout=subprocess.PIPE)
prev = None; keep = []; regions = None
side = int(240 * k)
for t in times:
    data = raw.stdout.read(W * H * 3)
    if len(data) < W * H * 3: break
    full = np.frombuffer(data, np.uint8).reshape(H, W, 3)
    f = full[max(0, y0):y1, max(0, x0):x1]
    if prev is not None:
        diff = np.abs(f.astype(np.int16) - prev.astype(np.int16)).max(axis=2)
        def part(a):
            big = a > 12
            return big.mean() * 100, a.mean()
        parts = {'side': part(diff[:, :side]), 'bar': part(diff[:int(52 * k), side:]), 'hero': part(diff[int(52 * k):int(560 * k), side:]), 'rows': part(diff[int(560 * k):, side:])}
        if any(p > 0.25 for p, _ in parts.values()):
            print(f'F {t:7.3f} ' + '  '.join(f'{n} {p:5.1f}% {a:5.1f}' for n, (p, a) in parts.items()))
            keep.append((t, f.copy()))
    prev = f.copy()
print('CHANGED FRAMES', len(keep))
limit = int(sys.argv[3]) if len(sys.argv) > 3 else 24
if len(keep) > limit:
    step = (len(keep) - 1) / (limit - 1); keep = [keep[round(i * step)] for i in range(limit)]
if keep:
    tw = 400; th = int(tw * keep[0][1].shape[0] / keep[0][1].shape[1]); cols = 4
    sheet = Image.new('RGB', (cols * tw, ((len(keep) + cols - 1) // cols) * (th + 14)))
    draw = ImageDraw.Draw(sheet)
    for i, (t, f) in enumerate(keep):
        x, y = i % cols * tw, i // cols * (th + 14)
        sheet.paste(Image.fromarray(f).resize((tw, th), Image.LANCZOS), (x, y + 14)); draw.text((x + 4, y + 1), f'{t:.3f}', fill='white')
    b = io.BytesIO(); sheet.save(b, 'JPEG', quality=62)
    data = base64.b64encode(b.getvalue()).decode()
    print(f'PICTURE {name} {len(data)}')
    for i in range(0, len(data), 4000): print('B64 ' + data[i:i + 4000])
    print(f'END {name}')
