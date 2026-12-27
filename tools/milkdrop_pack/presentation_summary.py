"""Check and summarize a paired Pi 4 HDMI benchmark against the standing roster."""

import argparse
import csv
from pathlib import Path
import statistics
import sys


ROSTER = Path(__file__).resolve().parents[2] / "docs/plans/11_milkdrop_pi4_suite.csv"


def summarize(roster, windows, before, after):
    """Require three settled 2-second windows per preset and variant."""
    if before == after:
        raise ValueError("choose distinct variants")
    runs = {}
    for row in windows:
        if row["settled"] == "1" and row["variant"] in (before, after):
            runs.setdefault((row["preset"], row["variant"]), []).append(row)

    results = []
    seen = set()
    for item in roster:
        name = item["preset"]
        if name in seen:
            raise ValueError(f"duplicate roster entry {name}")
        seen.add(name)
        result = dict(group=item["group"], preset=name)
        for label, variant in (("before", before), ("after", after)):
            samples = runs.get((name, variant), [])
            key = f"{name} ({variant})"
            if len(samples) != 3 or len({row["window"] for row in samples}) != 3:
                raise ValueError(f"{key} needs three distinct settled windows")
            settings = {(row["run"], row["rung"], row["mesh"], row["interval"]) for row in samples}
            if len(settings) != 1 or any(int(row["mesh_changes"]) for row in samples):
                raise ValueError(f"{key} has mixed settings")
            if any(int(row["pcm_silent"]) for row in samples):
                raise ValueError(f"{key} has missing audio")
            _, rung, mesh, interval = settings.pop()
            frames = sum(int(row["frames"]) for row in samples)
            if frames <= 0:
                raise ValueError(f"{key} has no frames")
            late = sum(int(row["late"]) for row in samples) / frames
            fps = statistics.mean(float(row["fps"]) for row in samples)
            target = 120 / int(interval)
            values = {
                "variant": variant, "fps": round(fps, 2), "rung": rung, "mesh": mesh,
                "target": target, "late_pct": round(100 * late, 2),
                "held": int(fps >= target * .98 and late <= .02),
                "mesh_ms": round(statistics.mean(float(row["mesh_ms"]) for row in samples), 3),
                "gpu_ms": round(statistics.mean(float(row["gpu_ms"]) for row in samples), 2),
            }
            result.update({f"{label}_{k}": v for k, v in values.items()})
        results.append(result)
    if not results:
        raise ValueError("empty roster")
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("windows", type=Path)
    parser.add_argument("before")
    parser.add_argument("after")
    parser.add_argument("--roster", type=Path, default=ROSTER)
    args = parser.parse_args()
    with args.roster.open(newline="") as roster, args.windows.open(newline="") as windows:
        try:
            results = summarize(csv.DictReader(roster), csv.DictReader(windows), args.before, args.after)
        except (KeyError, ValueError) as error:
            parser.error(str(error))
    writer = csv.DictWriter(sys.stdout, results[0].keys(), lineterminator="\n")
    writer.writeheader()
    writer.writerows(results)


if __name__ == "__main__":
    main()
