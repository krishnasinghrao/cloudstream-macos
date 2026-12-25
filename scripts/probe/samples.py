"""Prints the main thread's heaviest path of each sample file, short."""
import os, re, sys
for name in sorted(os.listdir(sys.argv[1])):
    path = os.path.join(sys.argv[1], name)
    text = open(path, errors="replace").read()
    if name == "vmmap.out":
        print("==== vmmap"); print(text[-7000:]); continue
    print("====", name)
    match = re.search(r"Call graph:\n(.*?)\n\n", text, re.S)
    if not match: print(text[:300]); continue
    lines = match.group(1).split("\n")
    # main thread only
    out, on = [], False
    for line in lines:
        if re.match(r"    \d+ Thread_", line):
            if on: break
            on = True
        if on: out.append(line)
    total = int(re.search(r"(\d+)", out[0]).group(1)) if out else 1
    shown, last = 0, None
    for line in out:
        m = re.match(r"^([ +!:|]*)(\d+) (.*)$", line)
        if not m or int(m.group(2)) < max(6, total * 0.07): continue
        what = re.sub(r"\s+\(in [^)]*\)|\s+load address.*|\s*\[0x.*|\s+\+ [\d,x.a-f]+", "", m.group(3))[:170]
        if what == last: continue
        last = what
        print(f"{len(m.group(1))//2:3d} {m.group(2):>5} {what}")
        shown += 1
        if shown > 150: break
