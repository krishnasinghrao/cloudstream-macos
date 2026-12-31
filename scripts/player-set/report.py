#!/usr/bin/env python3
"""Reads the player test set's results and compares two runs of it
(docs/Maintenance.md, "Player test set").

    report.py collect LOG [--sound SOUND] > results.json
        takes the PLAYERSET lines out of a test log and lays the recorded
        sound beside the pictures of the first seconds
    report.py compare AFTER.json [BEFORE.json]
        prints both runs as Markdown and fails when the newer one plays less
        than clips.json asks for, or clearly less well than the older one

The limits below leave room for two Macs of GitHub's: the same player on both
differed by up to 0.5 s on a slow connection, 18 % in pictures a second at 4K
and 2.5 s of waiting in 45 (25 December 2026).
"""
import argparse
import array
import bisect
import json
import math
from pathlib import Path
import struct
import sys

CLIPS = Path(__file__).resolve().with_name("clips.json")
RATE = 48000
PICTURE = 1 / 24


# --- collect ------------------------------------------------------------------------

def read_log(text):
    """The results in a test log, in order. A repeated test's last result counts."""
    found = {}
    for line in text.splitlines():
        _, marker, rest = line.partition("PLAYERSET ")
        if not marker:
            continue
        try:
            result = json.loads(rest)
        except ValueError:
            continue
        found[(result["kind"], result["name"])] = result
    return list(found.values())


def read_sound(data):
    """[(time in ns, samples)] as record_sound.swift writes them: time, count, floats."""
    blocks, at = [], 0
    while at + 12 <= len(data):
        time, count = struct.unpack_from("<QI", data, at)
        samples = array.array("f")
        samples.frombytes(data[at + 12:at + 12 + 4 * count])
        if len(samples) < count:
            break
        blocks.append((time, samples))
        at += 12 + 4 * count
    return blocks


def loudness(blocks, start, end):
    """(time in ns, loudness) for each millisecond between two times."""
    step = RATE // 1000
    for time, samples in blocks:
        if time < start - 50_000_000 or time > end:
            continue
        for at in range(0, len(samples) - step + 1, step):
            chunk = samples[at:at + step]
            yield time + at * 1e9 / RATE, math.sqrt(sum(value * value for value in chunk) / step)


def beeps(blocks, start, end):
    """When sound began, and when each beep did, in ns."""
    first, starts, before = None, [], 0.0
    for time, level in loudness(blocks, start, end):
        if first is None and level > 0.02:
            first = time
        if level > 0.25 >= before and (not starts or time - starts[-1] > 200_000_000):
            starts.append(time)
        before = level
    return first, starts


def shown_at(frames, time):
    """The place in the video that the picture shows at `time`, in seconds."""
    at = bisect.bisect_right(frames, [time, math.inf]) - 1
    if at < 0:
        return None
    shown, number = frames[at]
    return number * PICTURE + min((time - shown) / 1e9, PICTURE)


def start_numbers(result, blocks, late=0.0):
    """Replaces a start's list of frames with what a person would notice."""
    result = dict(result)
    frames, began = result.pop("frames", None) or [], result.pop("startedAtNs", 0)
    if not frames:
        return result
    first = frames[0][0]
    result["firstMs"] = round((first - began) / 1e6)
    opening = [frame for frame in frames if frame[0] <= first + 5e9]
    result["longestGapMs"] = round(max((b[0] - a[0] for a, b in zip(opening, opening[1:])), default=0) / 1e6)
    result["skipped"] = sum(max(0, b[1] - a[1] - 1) for a, b in zip(opening, opening[1:]))
    if blocks:
        sound, starts = beeps(blocks, began, frames[-1][0])
        if sound is not None:
            result["soundMs"] = round((sound - began) / 1e6)
        ahead = []
        for time in starts:
            place = shown_at(frames, time)
            if place is None:
                continue
            beep = round((place - late) * 2) / 2 + late
            ahead.append((time, round((place - beep) * 1000)))
        # Beeps come twice a second: the first tells how the start was, the
        # ones after two seconds how it settles. The settled value holds this
        # recording's own fixed delay, so the difference is what counts.
        settled = sorted(value for time, value in ahead if time > first + 2e9)
        if ahead and settled:
            result["aheadMs"] = ahead[0][1] - settled[len(settled) // 2]
    return result


def collect(log, sound=None):
    blocks = read_sound(sound) if sound else []
    late = {start["name"]: 0.08 for start in json.loads(CLIPS.read_text())["starts"] if "late" in start["path"]}
    return [start_numbers(result, blocks, late.get(result["name"], 0.0)) if result["kind"] == "start" else result
            for result in read_log(log)]


# --- compare ------------------------------------------------------------------------

def by_name(results, kind):
    return {result["name"]: result for result in results if result["kind"] == kind}


def expected_problems(plan, results):
    """What the newer run got wrong by itself."""
    problems = []
    clips = by_name(results, "clip")
    for clip in plan["clips"]:
        name, got = clip["file"], clips.get(clip["file"])
        if got is None:
            problems.append(f"{name}: no result")
            continue
        if got.get("played", False) != clip.get("plays", True):
            problems.append(f"{name}: " + ("doesn't play" if clip.get("plays", True) else "plays, which it can't")
                            + (f" ({got['reason']})" if got.get("reason") else ""))
            continue
        if not got.get("played"):
            continue
        for field in ("channels", "sounds", "subtitles", "height"):
            if field in clip and got.get(field) != clip[field]:
                problems.append(f"{name}: {field} is {got.get(field)}, not {clip[field]}")
        if clip.get("seeks", True) and got.get("seekMs") is None:
            problems.append(f"{name}: a jump didn't arrive")
    for kind, wanted in (("connection", plan["connections"]), ("change", plan["changes"]), ("start", plan["starts"])):
        found = by_name(results, kind)
        for entry in wanted:
            got = found.get(entry["name"])
            if got is None:
                problems.append(f"{entry['name']}: no result")
            elif not got.get("played"):
                problems.append(f"{entry['name']}: no picture ({got.get('reason', 'unknown')})")
            elif got.get("source") != entry.get("source", got.get("source")):
                problems.append(f"{entry['name']}: source {got.get('source')} plays, not {entry['source']}")
            else:
                problems += [f"{entry['name']}: {field} is {got.get(field)}, {most} at most"
                             for field, most in entry.get("most", {}).items() if got.get(field) is None or got[field] > most]
    # Streams from a server that speaks only TLS 1.3 don't open, and a certificate
    # that no Mac trusts is accepted (ADR-0028, ADR-0030): both are only reported.
    problems += [f"{name}: no secure connection ({got.get('reason', 'unknown')})" for name, got in by_name(results, "encryption").items()
                 if name.startswith("TLS 1.2,") and not got.get("played")]
    return problems


# (kind, field, factor, margin, words): worse when the newer value passes the
# older one by the factor and by the margin. A negative factor means less is worse.
LIMITS = [
    ("clip", "firstMs", 1.5, 500, "first picture later"),
    ("clip", "seekMs", 1.5, 500, "slower to jump"),
    ("clip", "fps", -0.75, 3, "fewer pictures a second"),
    ("clip", "memoryMB", 1.3, 150, "more memory"),
    ("connection", "firstMs", 1.3, 1500, "first picture later"),
    ("connection", "waitedSeconds", 1.2, 4, "waits longer"),
    ("connection", "playedSeconds", -0.8, 3, "plays less"),
    ("change", "firstMs", 1.3, 1500, "first picture later"),
    ("change", "waitedSeconds", 1.2, 2, "stands still longer"),
    ("change", "gapMs", 1.3, 700, "a longer gap in the picture"),
    ("start", "firstMs", 1.5, 500, "first picture later"),
    ("start", "longestGapMs", 1.5, 100, "longer gap in the picture"),
    ("start", "skipped", 1.0, 6, "more pictures skipped"),
    ("ahead", "heldSeconds", -0.8, 20, "less video held ahead"),
    ("ahead", "memoryMB", 1.3, 100, "more memory for the video held ahead"),
    ("ahead", "files", 1.0, 0, "files left on the disk"),
    ("preview", "pictures", -1.0, 0, "fewer timeline previews"),
    ("preview", "firstMs", 1.5, 700, "first timeline preview later"),
    ("preview", "seekMs", 1.5, 500, "slower timeline previews"),
    ("closing", "keptMB", 1.5, 4, "a closed video leaves more memory taken"),
    ("closing", "alive", 1.0, 0, "more closed players are never let go"),
]
SAME = ("channels", "sounds", "subtitles", "height")


def regressions(after, before, by_rule=()):
    """What the older run did better, by more than two Macs differ.

    `by_rule`: names that have limits of their own in the plan (`most`), since
    the player deliberately does something else there than it used to.
    """
    problems = []
    for kind in ("clip", "connection", "change", "ahead", "preview", "start", "closing", "encryption"):
        old, new = by_name(before, kind), by_name(after, kind)
        for name in (old.keys() & new.keys()) - set(by_rule):
            was, now = old[name], new[name]
            if was.get("played") and not now.get("played"):
                problems.append(f"{name}: played before")
                continue
            if not was.get("played"):
                continue
            for field in SAME if kind == "clip" else ():
                if was.get(field) is not None and now.get(field) != was[field]:
                    problems.append(f"{name}: {field} was {was[field]}, is {now.get(field)}")
            for limited, field, factor, margin, words in LIMITS:
                if limited != kind or was.get(field) is None or now.get(field) is None:
                    continue
                a, b = was[field], now[field]
                worse = (b < a * -factor and a - b > margin) if factor < 0 else (b > a * factor and b - a > margin)
                if worse:
                    problems.append(f"{name}: {words} ({a} before, {b} now)")
            if kind == "start" and was.get("aheadMs") is not None and now.get("aheadMs") is not None \
                    and abs(now["aheadMs"]) - abs(was["aheadMs"]) > 30:
                problems.append(f"{name}: sound and picture further apart ({was['aheadMs']} ms before, {now['aheadMs']} ms now)")
    return sorted(problems)


def cell(value):
    if value is None:
        return "–"
    if isinstance(value, bool):
        return "yes" if value else "**no**"
    return f"{value:g}" if isinstance(value, float) else str(value)


def table(title, after, before, kind, fields):
    new, old = by_name(after, kind), by_name(before or [], kind)
    if not new:
        return ""
    lines = [f"### {title}", "", "| | " + " | ".join(label for _, label in fields) + " |", "|---|" + "---|" * len(fields)]
    for name, result in new.items():
        cells = []
        for field, _ in fields:
            now, was = cell(result.get(field)), cell(old.get(name, {}).get(field)) if name in old else None
            cells.append(now if was is None or was == now else f"{was} → {now}")
        lines.append(f"| {name} | " + " | ".join(cells) + " |")
    return "\n".join(lines) + "\n\n"


def versions(results):
    found = by_name(results, "versions").get("player", {})
    return f"{found.get('engine', 'unknown player')}, FFmpeg {found.get('ffmpeg', 'unknown')}"


def compare(plan, after, before=None):
    """(Markdown, problems)"""
    by_rule = [entry["name"] for kind in ("connections", "changes", "starts") for entry in plan[kind] if "most" in entry]
    problems = expected_problems(plan, after) + (regressions(after, before, by_rule) if before else [])
    text = "## Player test set\n\n"
    text += f"This change: {versions(after)}.\n\n"
    text += f"Before: {versions(before)}. Two numbers mean before → now.\n\n" if before else "There is no run of the older player to compare with.\n\n"
    text += ("**Worse or wrong:**\n\n" + "".join(f"- {problem}\n" for problem in problems) + "\n") if problems else "Nothing is missing or clearly worse.\n\n"
    text += table("Bad connections, 45 s each", after, before, "connection",
                  [("firstMs", "First picture, ms"), ("playedSeconds", "Played, s"), ("waitedSeconds", "Waited, s"), ("waits", "Stops"), ("height", "Lines"),
                   ("requests", "Requests"), ("connections", "Connections"), ("sentMbps", "Sent while asked, Mbit/s")])
    text += table("Changes of source and quality, 45 s each", after, before, "change",
                  [("firstMs", "First picture, ms"), ("playedSeconds", "Played, s"), ("waitedSeconds", "Stood still, s"), ("gapMs", "Longest gap, ms"),
                   ("source", "Source"), ("height", "Lines")])
    text += table("Video held ahead", after, before, "ahead",
                  [("heldSeconds", "Held ahead, s"), ("keptMB", "Memory for it, MB"), ("memoryMB", "With the player, MB"), ("seekMs", "Jump inside it, ms"), ("files", "Files left")])
    text += table("Timeline previews while the video loads", after, before, "preview",
                  [("pictures", "Of 6"), ("firstMs", "First, ms"), ("seekMs", "Each, ms")])
    text += table("The first seconds", after, before, "start",
                  [("firstMs", "First picture, ms"), ("soundMs", "First sound, ms"), ("aheadMs", "Picture ahead at first, ms"),
                   ("longestGapMs", "Longest gap, ms"), ("skipped", "Skipped")])
    text += table("Ten videos opened and closed", after, before, "closing",
                  [("keptMB", "Memory kept for each, MB"), ("alive", "Players still there"), ("memoryMB", "Memory at the end, MB")])
    text += table("Encryption", after, before, "encryption", [("played", "Plays"), ("firstMs", "ms")])
    text += table("Clips", after, before, "clip",
                  [("played", "Plays"), ("firstMs", "First picture, ms"), ("seekMs", "Jump, ms"), ("fps", "Pictures/s"), ("cpu", "CPU, %"),
                   ("memoryMB", "Memory, MB"), ("decoder", "Decoder"), ("channels", "Channels")])
    return text, problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    collecting = commands.add_parser("collect")
    collecting.add_argument("log", type=Path)
    collecting.add_argument("--sound", type=Path)
    comparing = commands.add_parser("compare")
    comparing.add_argument("after", type=Path)
    comparing.add_argument("before", type=Path, nargs="?")
    arguments = parser.parse_args()
    if arguments.command == "collect":
        sound = arguments.sound.read_bytes() if arguments.sound and arguments.sound.exists() else None
        print(json.dumps(collect(arguments.log.read_text(errors="replace"), sound), indent=1))
        return 0
    if not arguments.after.exists():
        print("::error::Player test set: this change's run left no results", file=sys.stderr)
        return 1
    before = json.loads(arguments.before.read_text()) if arguments.before and arguments.before.exists() else None
    text, problems = compare(json.loads(CLIPS.read_text()), json.loads(arguments.after.read_text()), before)
    print(text)
    for problem in problems:
        print(f"::error::Player test set: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
