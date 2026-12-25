"""Inclusive CPU shares over all threads of `sample` files (idle leaves left out)."""
import re, sys
IDLE = re.compile(r"mach_msg|__psynch|kevent|__workq|semaphore_|__semwait|__select|nanosleep|__sigwait|read_nocancel|start_wqthread$|__ulock_wait|swtch_pri|poll\b")
total, incl, per = 0, {}, {}
for path in sys.argv[1:]:
    text = open(path, errors="replace").read()
    match = re.search(r"Call graph:\n(.*?)\n\nTotal number", text, re.S)
    if not match: print("no graph", path, text[:200]); continue
    lines = match.group(1).split("\n")
    nodes, thread = [], ""
    for line in lines:
        m = re.match(r"^([ +!:|]*)(\d+) (.*)$", line)
        if not m: continue
        nodes.append((len(m.group(1)), int(m.group(2)), re.sub(r"\s+load address.*|\s*\[0x.*|\s+\+ [\d,x.a-f]+", "", m.group(3))))
    stack = []
    for i, (depth, count, symbol) in enumerate(nodes):
        while stack and stack[-1][0] >= depth: stack.pop()
        stack.append((depth, symbol))
        kids, j = 0, i + 1
        while j < len(nodes) and nodes[j][0] > depth:
            if nodes[j][0] == depth + 2 or (j == i + 1): base = nodes[i + 1][0]
            if nodes[j][0] == base: kids += nodes[j][1]
            j += 1
        own = count - kids
        if own <= 0 or IDLE.search(symbol): continue
        total += own
        for name in {s for _, s in stack}: incl[name] = incl.get(name, 0) + own
        thread = stack[0][1]; per[thread] = per.get(thread, 0) + own
print("busy samples", total)
print("-- threads"); 
for n, c in sorted(per.items(), key=lambda x: -x[1])[:14]: print(f"  {100*c/max(total,1):5.1f}% {n[:140]}")
print("-- app symbols")
for n, c in sorted((x for x in incl.items() if "(in CloudStream)" in x[0]), key=lambda x: -x[1])[:45]: print(f"  {100*c/max(total,1):5.1f}% {n[:170]}")
print("-- system symbols")
for n, c in sorted((x for x in incl.items() if "(in CloudStream)" not in x[0] and "Thread_" not in x[0]), key=lambda x: -x[1])[:60]: print(f"  {100*c/max(total,1):5.1f}% {n[:130]}")
