#!/usr/bin/env python3
"""Measures what one built CloudStream.app costs while nobody uses it.

    scripts/idle_cost.py <CloudStream.app> <long video> <output folder> [--seconds N] [--settle N]

Launches the app twice with a private temporary root: once on Home, once with
the video, and brings each into the states a person leaves it in (in front,
minimized, hidden, paused, playing out of sight, closed). For every state it
records the processor time and the wake-ups of the app and of each process it
started, and the processor time of the screen drawing (WindowServer). Needs a
Mac whose System Events may be scripted, such as GitHub's.
"""
import argparse, ctypes, json, os, pathlib, plistlib, re, shutil, signal, subprocess, sys, tempfile, time


class Usage(ctypes.Structure):
    """`rusage_info_v4` of <sys/resource.h>, as far as it is read here."""
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in (
        "user", "system", "idle_wakeups", "interrupt_wakeups", "pageins", "wired", "resident", "footprint",
        "started", "exited", "child_user", "child_system", "child_idle_wakeups", "child_interrupt_wakeups",
        "child_pageins", "child_elapsed", "disk_read", "disk_written")] + [("rest", ctypes.c_uint64 * 40)]


class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


def usage(pid):
    system = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    base = Timebase()
    system.mach_timebase_info(ctypes.byref(base))
    info = Usage()
    if system.proc_pid_rusage(pid, 4, ctypes.byref(info)) != 0:
        return None
    seconds = (info.user + info.system) * base.numer / base.denom / 1e9
    return {"cpu": seconds, "wakeups": info.idle_wakeups + info.interrupt_wakeups,
            "written": info.disk_written, "footprint": info.footprint}


def clock(text):
    """`ps` prints [[days-]hours:]minutes:seconds.hundredths."""
    days, _, rest = text.rpartition("-")
    total = 0.0
    for part in rest.split(":"):
        total = total * 60 + float(part)
    return total + (int(days) * 86400 if days else 0)


def processes():
    found = {}
    for line in subprocess.run(["ps", "-axo", "pid=,ppid=,time=,command="], capture_output=True, text=True).stdout.splitlines():
        pid, parent, spent, command = line.split(None, 3)
        found[int(pid)] = (int(parent), clock(spent), command)
    return found


def family(root, table):
    members, grown = {root}, True
    while grown:
        grown = False
        for pid, (parent, _, _) in table.items():
            if parent in members and pid not in members:
                members.add(pid)
                grown = True
    return members


def label(command):
    if "/Contents/MacOS/CloudStream" in command:
        return "app"
    if "WebKit" in command:
        return "web page"
    if "java" in command:
        return "worker" if "orker" in command.split("java", 1)[1] else "engine"
    return pathlib.Path(command.split(" ")[0]).name


def measure(app, seconds):
    before = processes()
    start = {pid: usage(pid) for pid in family(app, before)}
    began = time.monotonic()
    time.sleep(seconds)
    after, took = processes(), time.monotonic() - began
    rows = {}
    for pid in sorted(family(app, after)):
        now, then = usage(pid), start.get(pid)
        if not now:
            continue
        then = then or {"cpu": 0, "wakeups": 0, "written": 0}
        name = label(after[pid][2])
        row = rows.setdefault(name, {"cpu_percent": 0.0, "wakeups_per_second": 0.0, "written_kb": 0, "memory_mb": 0, "count": 0})
        row["cpu_percent"] += 100 * (now["cpu"] - then["cpu"]) / took
        row["wakeups_per_second"] += (now["wakeups"] - then["wakeups"]) / took
        row["written_kb"] += (now["written"] - then["written"]) // 1024
        row["memory_mb"] += now["footprint"] // 1048576
        row["count"] += 1
    others = sorted(((100 * (spent - before[pid][1]) / took, command.split(" -")[0].rsplit("/", 1)[-1][:50])
                     for pid, (_, spent, command) in after.items() if pid in before), reverse=True)
    screen = sum(share for share, name in others if name.startswith("WindowServer"))
    return {"seconds": round(took), "processes": rows, "window_server_percent": screen, "busiest": others[:10]}


def script(text):
    done = subprocess.run(["osascript", "-e", text], capture_output=True, text=True, timeout=60)
    if done.returncode:
        print(f"  script failed: {text}\n  {done.stderr.strip()}", flush=True)
    return done.returncode == 0


def events(pid, text):
    return script(f'tell application "System Events" to tell (first process whose unix id is {pid}) to {text}')


class App:
    def __init__(self, bundle, output, name, video=None):
        self.root = pathlib.Path(tempfile.mkdtemp(prefix="cloudstream-idle."))
        self.status = self.root / "status.json"
        self.output, self.name = output, name
        environment = dict(os.environ, CS_IN_MEMORY_DB="1", CS_TEST_ROOT=str(self.root), CS_SMOKE_STATUS_FILE=str(self.status))
        if video:
            environment["CS_SMOKE_PLAY"] = str(video)
        log = open(output / f"{name}.log", "w")
        self.process = subprocess.Popen([bundle / "Contents/MacOS/CloudStream"], env=environment, stdout=log, stderr=log)
        self.pid = self.process.pid
        self.wait(lambda status: status.get("phase") == "usable", 120, "the engine")
        if video:
            self.wait(lambda status: status.get("checks", {}).get("played", 0) >= 1, 90, "the video")

    def wait(self, ready, limit, what):
        end = time.monotonic() + limit
        while time.monotonic() < end:
            try:
                if ready(json.loads(self.status.read_text())):
                    return
            except (OSError, ValueError):
                pass
            if self.process.poll() is not None:
                sys.exit(f"the app ended while waiting for {what}")
            time.sleep(0.5)
        sys.exit(f"no sign of {what} after {limit} s")

    def picture(self, state):
        subprocess.run(["screencapture", "-x", self.output / f"{self.name}-{state}.png"])

    def profile(self, state):
        for pid in sorted(family(self.pid, processes())):
            subprocess.run(["sample", str(pid), "10", "-file", self.output / f"{self.name}-{state}-{pid}.sample.txt"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def quit(self):
        self.process.send_signal(signal.SIGTERM)
        try:
            self.process.wait(30)
        except subprocess.TimeoutExpired:
            self.process.kill()
        shutil.rmtree(self.root, ignore_errors=True)


def minimized(pid, yes, window="window 1"):
    return events(pid, f'set value of attribute "AXMinimized" of {window} to {str(yes).lower()}')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=pathlib.Path)
    parser.add_argument("video", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    parser.add_argument("--seconds", type=int, default=180)
    parser.add_argument("--settle", type=int, default=30)
    options = parser.parse_args()
    options.output.mkdir(parents=True, exist_ok=True)
    version = plistlib.loads((options.app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    results = {}

    def state(app, name, *steps):
        for step in steps:
            step()
            time.sleep(1)
        time.sleep(options.settle)
        app.picture(name)
        results[name] = result = measure(app.pid, options.seconds)
        parts = [f"{who} {row['cpu_percent']:.2f} % {row['wakeups_per_second']:.1f}/s" for who, row in result["processes"].items()]
        print(f"IDLE {version} {name}: " + ", ".join(parts) + f", screen {result['window_server_percent']:.2f} %", flush=True)
        app.profile(name)

    def menu(app, item):
        return lambda: events(app.pid, f'click menu item "{item}" of menu "Playback" of menu bar 1')

    home = App(options.app, options.output, "home")
    pid = home.pid
    time.sleep(5)
    # The welcome sheet of a first launch.
    script('tell application "System Events" to key code 53')
    events(pid, 'click button "Set Up Later" of sheet 1 of window 1')
    time.sleep(60)
    state(home, "home-front", lambda: events(pid, "set frontmost to true"))
    state(home, "home-behind", lambda: script('tell application "Finder" to activate'))
    state(home, "home-minimized", lambda: minimized(pid, True))
    state(home, "home-hidden", lambda: minimized(pid, False), lambda: events(pid, "set visible to false"))
    home.quit()

    player = App(options.app, options.output, "player", options.video.resolve())
    pid = player.pid
    events(pid, "set frontmost to true")
    print(subprocess.run(["osascript", "-e", f'tell application "System Events" to tell (first process whose unix id is {pid}) to get name of every window'],
                         capture_output=True, text=True).stdout, flush=True)
    state(player, "playing")
    state(player, "playing-minimized", lambda: minimized(pid, True))
    state(player, "paused-minimized", menu(player, "Pause"))
    state(player, "paused", lambda: minimized(pid, False), lambda: events(pid, "set frontmost to true"))
    state(player, "closed", lambda: script('tell application "System Events" to key code 53'),
          lambda: events(pid, 'click button 1 of window 1'))
    state(player, "closed-minimized", lambda: minimized(pid, True))
    player.quit()
    (options.output / "idle.json").write_text(json.dumps({"version": version, "states": results}, indent=1))


if __name__ == "__main__":
    main()
