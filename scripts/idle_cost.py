#!/usr/bin/env python3
"""Measures what one built CloudStream.app costs while nobody uses it.

    scripts/idle_cost.py <CloudStream.app> <long video> <output folder> [--seconds N] [--settle N] [--check]

Launches the app twice with a private temporary root: once on Home, once with
the video, and brings each into the states a person leaves it in (in front,
minimized, hidden, paused, playing out of sight, closed). For every state it
records the processor time and the wake-ups of the app and of each process it
started, the processor time of the screen drawing (WindowServer), and whether
the app keeps the display on. Needs a Mac whose System Events may be scripted,
such as GitHub's; it shows no heat and no battery use, and GitHub's Macs have no
real graphics chip.

`--check` fails when a state costs more than LIMITS: the package workflow runs
it on every build people get. The video must be longer than the measuring.
"""
import argparse
import ctypes
import json
import os
import pathlib
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.request


# Percent of one core and wake-ups a second for the app, and whether it may keep
# the display on. Idle, it uses about 0.1 % and wakes once in two seconds.
IDLE = (1.5, 8, False)
LIMITS = {"home-front": IDLE, "home-minimized": IDLE, "home-hidden": IDLE, "paused": IDLE, "paused-minimized": IDLE,
          "closed": IDLE, "closed-minimized": IDLE, "playing-minimized": (25, 80, False)}
# The engine runs without a window of its own: the same in every state. It wakes
# about 18 times a second.
ENGINE = (1.5, 30)
# MB, the app and its engine together with no video opened yet: twice the goal in
# docs/Rules.md, because GitHub's Macs differ. It is there to notice a doubling.
MEMORY = 320


def over_limit(name, result):
    """What a state costs too much of, as sentences."""
    if name not in LIMITS:
        return []
    cpu, wakeups, display = LIMITS[name]
    found = []
    for who, (most, often) in {"app": (cpu, wakeups), "engine": ENGINE}.items():
        row = result["processes"].get(who)
        if not row:
            found.append(f"{name}: the {who} wasn't there to measure")
            continue
        if row["cpu_percent"] > most:
            found.append(f"{name}: the {who} used {row['cpu_percent']:.2f} % of a core, more than {most} %")
        if row["wakeups_per_second"] > often:
            found.append(f"{name}: the {who} woke the processor {row['wakeups_per_second']:.0f} times a second, more than {often}")
    memory = sum(row["memory_mb"] for row in result["processes"].values())
    if name.startswith("home") and memory > MEMORY:
        found.append(f"{name}: the app and the engine hold {memory} MB, more than {MEMORY} MB")
    if result["display_on"] and not display:
        found.append(f"{name}: the app keeps the display on")
    return found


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
        parts = line.split(None, 3)
        if len(parts) == 4:  # a process that is ending may have no command
            found[int(parts[0])] = (int(parts[1]), clock(parts[2]), parts[3])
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
    held = subprocess.run(["pmset", "-g", "assertions"], capture_output=True, text=True).stdout
    display_on = any(f"pid {app}(" in line and "PreventUserIdleDisplaySleep" in line for line in held.splitlines())
    return {"seconds": round(took), "processes": rows, "display_on": display_on, "window_server_percent": screen, "busiest": others[:10]}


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
        self.endpoint = self.root / "endpoint.json"
        environment = dict(os.environ, CS_IN_MEMORY_DB="1", CS_TEST_ROOT=str(self.root), CS_SMOKE_STATUS_FILE=str(self.status),
                           CS_LIVE_ENDPOINT_FILE=str(self.endpoint))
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
                break
            time.sleep(0.5)
        ended = self.process.poll() is not None
        self.quit()
        sys.exit(f"the app ended while waiting for {what}" if ended else f"no sign of {what} after {limit} s")

    def install(self, files):
        """Has extension files installed and their processes running, through the engine's own address."""
        end = time.monotonic() + 30
        while not self.endpoint.exists() and time.monotonic() < end:
            time.sleep(0.5)
        endpoint = json.loads(self.endpoint.read_text())
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

        def call(path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{endpoint['port']}/{path}",
                data=None if body is None else json.dumps(body).encode(),
                headers={"Authorization": f"Bearer {endpoint['token']}", "Content-Type": "application/json"})
            with opener.open(request, timeout=120) as answer:
                return json.loads(answer.read() or b"null")

        call("extensions/settings", {"developerMode": True})
        for file in files:
            installed = call("extensions/developer/install", {"path": str(file.resolve())})
            call("plugins/setEnabled", {"installationId": installed["id"], "enabled": True})
        # A search asks every extension, which starts its process.
        with opener.open(urllib.request.Request(f"http://127.0.0.1:{endpoint['port']}/search/stream?q=anything",
                                                headers={"Authorization": f"Bearer {endpoint['token']}"}), timeout=120) as answer:
            answer.read()

    def quit(self):
        self.process.send_signal(signal.SIGTERM)
        try:
            self.process.wait(30)
        except subprocess.TimeoutExpired:
            self.process.kill()
        shutil.rmtree(self.root, ignore_errors=True)


def minimized(pid, yes, window="window 1"):
    return events(pid, f'set value of attribute "AXMinimized" of {window} to {str(yes).lower()}')


def windows(pid):
    done = subprocess.run(["osascript", "-e", f'tell application "System Events" to tell (first process whose unix id is {pid}) '
                           'to get {name, value of attribute "AXMinimized", size} of every window'], capture_output=True, text=True)
    return done.stdout.strip()


def placed(name, listed):
    """Whether the state was reached: a quiet app proves nothing if the video had closed. `listed` is `windows`' answer."""
    titles = listed.split(", ")
    count = len(titles) // 4
    out_of_sight = dict(zip(titles[:count], titles[count:2 * count]))
    if name.startswith(("playing", "paused")):
        return out_of_sight.get("Smoke") == ("true" if name.endswith("minimized") else "false")
    return "Smoke" not in out_of_sight and out_of_sight.get("Home") == ("true" if name.endswith("minimized") else "false")


def threads(app, seconds=20):
    """Which threads wake up, by name where the thread has one."""
    table = processes()
    for pid in sorted(family(app.pid, table)):
        name = label(table[pid][2])
        if name in ("engine", "worker"):
            os.kill(pid, signal.SIGQUIT)  # a Java thread dump, with each thread's number, into the engine's log
        done = subprocess.run(["sudo", "-n", "dtrace", "-q", "-x", "ustackframes=12", "-n",
                               f"sched:::on-cpu /pid == {pid}/ {{ @[tid] = count(); @s[ustack()] = count(); }} "
                               f"tick-{seconds}s {{ trunc(@, 12); printa(@); trunc(@s, 8); printa(@s); exit(0); }}"], capture_output=True, text=True)
        print(f"THREADS {name} {pid} in {seconds} s\n{done.stdout or done.stderr}", flush=True)
    for log in sorted((app.root / "Logs").glob("*stdout*")):
        named = [line for line in log.read_text(errors="replace").splitlines() if "nid=0x" in line]
        print("\n".join("JAVA " + line[:170] for line in named), flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=pathlib.Path)
    parser.add_argument("video", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    parser.add_argument("--seconds", type=int, default=180)
    parser.add_argument("--settle", type=int, default=30)
    parser.add_argument("--part", choices=["home", "extensions", "player"], help="only these states")
    parser.add_argument("--extension", type=pathlib.Path, action="append", default=[], help="an extension file to have running")
    parser.add_argument("--check", action="store_true", help="fail when a state costs more than LIMITS")
    parser.add_argument("--threads", action="store_true", help="also name what wakes up (needs sudo and dtrace)")
    options = parser.parse_args()
    options.output.mkdir(parents=True, exist_ok=True)
    version = plistlib.loads((options.app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    results, astray = {}, []

    def state(app, name, *steps, why=False):
        for step in steps:
            step()
            time.sleep(1)
        time.sleep(options.settle)
        result = measure(app.pid, options.seconds)
        if options.check and over_limit(name, result):
            print(f"  again: {over_limit(name, result)}", flush=True)  # GitHub's Macs are busy with their own work at times
            time.sleep(options.settle)
            result = measure(app.pid, options.seconds)
        results[name] = result
        parts = [f"{who} x{row['count']} {row['cpu_percent']:.2f} % {row['wakeups_per_second']:.1f}/s {row['memory_mb']} MB"
                 for who, row in result["processes"].items()]
        print(f"IDLE {version} {name}: " + ", ".join(parts) + f", screen {result['window_server_percent']:.2f} %, display kept on: {'yes' if result['display_on'] else 'no'}", flush=True)
        there = windows(app.pid)
        if not placed(name, there):
            astray.append(f"{name}: the windows are not as they should be ({there})")
        print(f"  windows {there}; busiest {[(round(share, 1), who) for share, who in result['busiest'][:5]]}", flush=True)
        if why and options.threads:
            threads(app)

    if options.part in (None, "home", "extensions"):
        home = App(options.app, options.output, "home")
        pid = home.pid
        time.sleep(5)
        script('tell application "System Events" to key code 53')
        kind = "home"
        if options.part == "extensions":
            kind = "extensions"
            home.install(options.extension)
        time.sleep(45)
        state(home, f"{kind}-front", lambda: events(pid, "set frontmost to true"))
        state(home, f"{kind}-minimized", lambda: minimized(pid, True), why=True)
        state(home, f"{kind}-hidden", lambda: minimized(pid, False), lambda: events(pid, "set visible to false"))
        home.quit()

    if options.part in (None, "player"):
        player = App(options.app, options.output, "player", options.video.resolve())
        pid = player.pid
        player_window = 'window "Smoke"'
        front = lambda: events(pid, "set frontmost to true")  # noqa: E731
        show = lambda: minimized(pid, False, player_window)  # noqa: E731
        hide = lambda: minimized(pid, True, player_window)  # noqa: E731
        raised = lambda: events(pid, f'perform action "AXRaise" of {player_window}')  # noqa: E731

        def press(code):
            return lambda: script(f'tell application "System Events" to key code {code}')
        state(player, "playing", front, raised, why=True)
        state(player, "playing-minimized", hide, why=True)
        state(player, "paused", show, front, raised, press(49), why=True)
        state(player, "paused-minimized", hide)
        state(player, "closed", show, front, raised, press(53), why=True)
        state(player, "closed-minimized", lambda: minimized(pid, True))
        player.quit()
    (options.output / "idle.json").write_text(json.dumps({"version": version, "states": results}, indent=1))
    if options.check:
        found = astray + [line for name, result in results.items() for line in over_limit(name, result)]
        print("\n".join(["idle cost: FAILED", *found]) if found else "idle cost: PASSED", flush=True)
        sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
