#!/usr/bin/env python3
"""Sums up how fast plays start, from the app's own logs.

Reads player.start (a start that reached its first frame),
player.start_ended (one that failed, was closed or was replaced first)
and solve.finished from the client log, and worker.started from the
engine log. Prints counts, the median and 75th percentile of each stage
and how often a start ended without a frame.

Usage:
    scripts/start_report.py                 # the default log folders
    scripts/start_report.py --since 2026-12-12
    scripts/start_report.py --client path/to/client.log --daemon path/to/daemon.log
    scripts/start_report.py --json          # the same numbers as JSON

Rotated files (client.log.1, daemon.log.1 ...) are read with the live one.
Nothing leaves the machine; the report holds no titles or sites.
"""
from __future__ import annotations

import argparse
import json
import statistics
import sys
from datetime import datetime, timezone
from pathlib import Path

CLIENT_DIR = Path.home() / "Library/Logs/CloudStreamMac"
DAEMON_DIR = Path.home() / ".cloudstream-macos/logs"

# Stage gaps, as (name, from field, to field). A start without either
# field is left out of that gap.
GAPS = [
    ("ask for links", None, "links_ms"),
    ("links to first link", "links_ms", "first_link_ms"),
    ("first link to load", "first_link_ms", "load_ms"),
    ("open the stream", "load_ms", "opened_ms"),
    # Its two parts (newer logs only): the app handing the stream to
    # mpv, then the network and mpv's probing of the stream.
    ("  hand to the player", "load_ms", "started_ms"),
    ("  connect and probe", "started_ms", "opened_ms"),
    ("first frame", "opened_ms", "frame_ms"),
]


def log_files(path: Path) -> list[Path]:
    """The file and its rotated copies, oldest first."""
    rotated = sorted(path.parent.glob(path.name + ".*"), key=lambda p: p.name, reverse=True)
    return [p for p in rotated if p.suffix.lstrip(".").isdigit()] + ([path] if path.exists() else [])


def read_lines(paths: list[Path]):
    for path in paths:
        for files in log_files(path):
            with files.open(encoding="utf-8", errors="replace") as handle:
                for raw in handle:
                    raw = raw.strip()
                    if not raw.startswith("{"):
                        continue
                    try:
                        yield json.loads(raw)
                    except json.JSONDecodeError:
                        continue


def when(record: dict) -> datetime | None:
    try:
        return datetime.fromisoformat(str(record.get("ts", "")).replace("Z", "+00:00"))
    except ValueError:
        return None


def fields_of(record: dict) -> dict:
    """Client lines are flat; engine lines keep their fields apart."""
    nested = record.get("fields")
    return nested if isinstance(nested, dict) else record


def number(value) -> float | None:
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def summary(values: list[float]) -> dict:
    if not values:
        return {"n": 0}
    ordered = sorted(values)
    p75 = ordered[min(len(ordered) - 1, int(round(0.75 * (len(ordered) - 1))))]
    return {"n": len(ordered), "median": statistics.median(ordered), "p75": p75, "min": ordered[0], "max": ordered[-1]}


def collect(client: list[Path], daemon: list[Path], since: datetime | None) -> dict:
    shown, ended, solves, workers, searches, choices = [], [], [], [], [], []
    for record in read_lines(client):
        stamp = when(record)
        if since and (stamp is None or stamp < since):
            continue
        event = record.get("event")
        if event == "player.start":
            shown.append(fields_of(record))
        elif event == "player.start_ended":
            ended.append(fields_of(record))
        elif event == "player.start_choice":
            choices.append(fields_of(record))
        elif event == "solve.finished":
            solves.append(fields_of(record))
    for record in read_lines(daemon):
        stamp = when(record)
        if since and (stamp is None or stamp < since):
            continue
        if record.get("event") == "worker.started":
            workers.append(fields_of(record))
        elif record.get("event") == "search.finished":
            searches.append(fields_of(record))
    return report(shown, ended, solves, workers, searches, choices)


def chosen(choices: list[dict]) -> dict:
    """Which link the starts played, against the best one found (since the release after 1.7.0)."""
    def below(f):
        best, played = number(f.get("best")), number(f.get("played"))
        return f.get("sound") == "other" or bool(best and played and played < best)

    return {
        "n": len(choices),
        "below_best": sum(1 for f in choices if below(f)),
        "below_best_found_within_3s": sum(1 for f in choices if below(f) and (number(f.get("best_ms")) or 0) <= 3000),
        "best_after_ms": summary([v for v in (number(f.get("best_ms")) for f in choices) if v is not None]),
        "held": summary([v for v in (number(f.get("held_ms")) for f in choices) if v]),
        "changed": sum(1 for f in choices if (number(f.get("changes")) or 0) > 0),
        "changed_late": sum(1 for f in choices if str(f.get("late")) == "1"),
    }


def report(shown: list[dict], ended: list[dict], solves: list[dict], workers: list[dict], searches: list[dict],
           choices: list[dict] | None = None) -> dict:
    def frame(f):
        return number(f.get("frame_ms"))

    by_path: dict[str, list[float]] = {}
    for f in shown:
        if frame(f) is not None:
            by_path.setdefault(str(f.get("path", "?")), []).append(frame(f))

    gaps = {}
    for name, start, end in GAPS:
        values = []
        for f in shown:
            b = number(f.get(end))
            a = 0.0 if start is None else number(f.get(start))
            if a is not None and b is not None and b >= a:
                values.append(b - a)
        gaps[name] = summary(values)

    challenged = [frame(f) for f in shown if (number(f.get("challenges")) or 0) > 0 and frame(f) is not None]
    plain = [frame(f) for f in shown if (number(f.get("challenges")) or 0) == 0 and frame(f) is not None]

    outcomes: dict[str, list[float]] = {}
    for f in ended:
        outcomes.setdefault(str(f.get("outcome", "?")), []).append(number(f.get("ms")) or 0.0)
    total = len(shown) + len(ended)

    solve_outcomes: dict[str, int] = {}
    for f in solves:
        key = str(f.get("outcome", f.get("result", "?")))
        solve_outcomes[key] = solve_outcomes.get(key, 0) + 1
    # What the site showed when an attempt ran out of time (1.7.0 and later).
    timeout_pages: dict[str, int] = {}
    for f in solves:
        if f.get("outcome") == "timeout" and "page" in f:
            timeout_pages[str(f["page"])] = timeout_pages.get(str(f["page"]), 0) + 1
    since_stop = [v for v in (number(f.get("sinceStopMs")) for f in workers) if v is not None]

    return {
        "starts": total,
        "first_frame": summary([frame(f) for f in shown if frame(f) is not None]),
        "by_path": {path: summary(values) for path, values in sorted(by_path.items())},
        "stages": gaps,
        "with_challenge": summary(challenged),
        "without_challenge": summary(plain),
        "later_mirror": sum(1 for f in shown if (number(f.get("mirror")) or 1) > 1),
        "retried": sum(1 for f in shown if str(f.get("retried")) == "1"),
        "ended_without_frame": {name: summary(values) for name, values in sorted(outcomes.items())},
        "ended_share": round(len(ended) / total, 3) if total else 0.0,
        "challenges": solve_outcomes,
        "timeout_pages": timeout_pages,
        "worker_restarts_within_30s": sum(1 for v in since_stop if v < 30_000),
        "choices": chosen(choices or []),
        "searches": len(searches),
        "starts_per_search": round(sum(number(f.get("started")) or 0 for f in searches) / len(searches), 2) if searches else None,
        "worker_start": summary([v for v in (number(f.get("ms")) for f in workers) if v is not None]),
        "worker_wait": summary([v for v in (number(f.get("waitMs")) for f in workers) if v is not None]),
    }


def seconds(ms) -> str:
    return f"{ms / 1000:.1f} s"


def line(label: str, s: dict) -> str:
    if not s.get("n"):
        return f"  {label}: none"
    return (f"  {label}: {s['n']}, median {seconds(s['median'])}, p75 {seconds(s['p75'])}"
            f" ({seconds(s['min'])} to {seconds(s['max'])})")


def render(r: dict) -> str:
    out = [f"Starts: {r['starts']} ({r['first_frame'].get('n', 0)} reached a frame, "
           f"{round(r['ended_share'] * 100)}% ended without one)"]
    out.append(line("time to first frame", r["first_frame"]))
    out.append("By path:")
    out += [line(path, s) for path, s in r["by_path"].items()] or ["  none"]
    out.append("Stages (starts that reached a frame):")
    out += [line(name, s) for name, s in r["stages"].items()]
    c = r["choices"]
    if c["n"]:
        out.append(f"Choice of the first link ({c['n']} starts): {c['below_best']} played less than the best one found, "
                   f"{c['below_best_found_within_3s']} of them although it was there within 3 s")
        out.append(line("the best link came after", c["best_after_ms"]))
        out.append(line("picture held back", c["held"]))
        out.append(f"  changed before the picture: {c['changed']}; just after it: {c['changed_late']}")
    out.append("Challenges:")
    out.append(line("starts with a challenge", r["with_challenge"]))
    out.append(line("starts without one", r["without_challenge"]))
    if r["challenges"]:
        out.append("  solve outcomes: " + ", ".join(f"{k} {v}" for k, v in sorted(r["challenges"].items())))
    if r["timeout_pages"]:
        out.append("  what the site showed at a timeout: " + ", ".join(f"{k} {v}" for k, v in sorted(r["timeout_pages"].items())))
    out.append(f"Played from a later mirror: {r['later_mirror']}; framed after Try Again: {r['retried']}")
    out.append("Ended without a frame:")
    out += [line(name, s) for name, s in r["ended_without_frame"].items()] or ["  none"]
    out.append("Extension workers:")
    out.append(line("start", r["worker_start"]))
    out.append(line("wait for a slot", r["worker_wait"]))
    out.append(f"  started again within 30 s of their stop: {r['worker_restarts_within_30s']}")
    if r["searches"]:
        out.append(f"  searches: {r['searches']}, {r['starts_per_search']} extensions started for each")
    return "\n".join(out)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--client", type=Path, action="append", help="client.log (default: the app's log folder)")
    parser.add_argument("--daemon", type=Path, action="append", help="daemon.log (default: the engine's log folder)")
    parser.add_argument("--since", help="only lines on or after this date or time (ISO 8601, UTC if no zone)")
    parser.add_argument("--json", action="store_true", help="print JSON instead of text")
    args = parser.parse_args(argv)
    since = None
    if args.since:
        since = datetime.fromisoformat(args.since.replace("Z", "+00:00"))
        if since.tzinfo is None:
            since = since.replace(tzinfo=timezone.utc)
    result = collect(args.client or [CLIENT_DIR / "client.log"], args.daemon or [DAEMON_DIR / "daemon.log"], since)
    print(json.dumps(result, indent=2) if args.json else render(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
