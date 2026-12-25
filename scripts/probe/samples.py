"""Prints the main thread's heaviest path of each sample file, short."""
import os, re, sys
for name in sorted(os.listdir(sys.argv[1])):
    path = os.path.join(sys.argv[1], name)
    text = open(path, errors="replace").read()
    if name.startswith("vmmap"):
        print("====", name); print(text[-7000:]); continue
    if name.startswith("heap"):
        print("====", name); print("\n".join(line[:120] for line in text.split("\n")[:70])); print("\n".join(line[:120] for line in text.split("\n") if re.search("Artwork|NSImage|CGImage|CA::|StoredMedia|SavedTitle|PosterCard", line))); continue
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
    # inclusive counts per app symbol, each counted once per stack
    stack, sums, tops = [], {}, {}
    for line in out:
        m = re.match(r"^([ +!:|]*)(\d+) (.*)$", line)
        if not m: continue
        depth, count = len(m.group(1)), int(m.group(2))
        symbol = re.sub(r"\s+load address.*|\s*\[0x.*|\s+\+ [\d,x.a-f]+", "", m.group(3))
        while stack and stack[-1][0] >= depth: stack.pop()
        names = {entry[1] for entry in stack}
        if symbol not in names: sums[symbol] = sums.get(symbol, 0) + count
        stack.append((depth, symbol))
    whole = max(sums.values(), default=1)
    print("-- app symbols, % of the main thread")
    mine = sorted((item for item in sums.items() if "(in CloudStream)" in item[0]), key=lambda item: -item[1])[:28]
    for symbol, count in mine: print(f"   {100*count/whole:5.1f}% {symbol[:150]}")
    if name.startswith("scroll"):
        other = sorted((item for item in sums.items() if "(in CloudStream)" not in item[0]), key=lambda item: -item[1])
        print("-- others")
        for symbol, count in [item for item in other if item[1] < whole * 0.6][:45]: print(f"   {100*count/whole:5.1f}% {symbol[:150]}")
        continue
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
