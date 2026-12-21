"""Read Studio performance JSONL without starting Prism or accessing audio."""
import argparse
import json
from collections import Counter
from datetime import datetime
from pathlib import Path
from statistics import mean, median


def read_log(path):
    with path.open() as stream:
        return [json.loads(line) for line in stream if line.strip()]


def summarize(label, rows, capacity):
    chunks = [r for r in rows if r["type"] == "chunk"]
    systems = [r for r in rows if r["type"] == "system"]
    print(label, "chunks", len(chunks), "underrun events",
          sum(r.get("name") == "underrun" for r in rows))
    if chunks:
        work = sum(c["total"] for c in chunks)
        emitted = sum(c["emitted"] for c in chunks)
        print(f'  median eval {median(c["gpu"] for c in chunks):.3f}s, '
              f'eval share {sum(c["gpu"] for c in chunks)/work:.1%}, '
              f'max work {max(c["total"] for c in chunks):.3f}s, '
              f'work/emitted {work:.2f}/{emitted:.2f}s, '
              f'peak backlog {max(c["backlog"] for c in chunks):.3f}s')
        # Compare inferred input received with elapsed time between estimated
        # chunk starts. Only meaningful for uninterrupted live processing.
        residuals = []
        for a, b in zip(chunks, chunks[1:]):
            if b["afterRestart"]:
                continue
            interval = (b["time"] - a["time"]) / 1000 + a["total"] - b["total"]
            received = b["backlog"] - a["backlog"] + b["emitted"]
            residuals.append(abs(interval - received))
        if residuals:
            print(f'  max absolute input timing residual {max(residuals):.4f}s')
        # Headroom is sampled BEFORE resampling. The consumer may run meanwhile.
        excess = [(c["id"], c["headroom"] + c["emitted"] - capacity, c["resampleOut"])
                  for c in chunks if c["headroom"] + c["emitted"] > capacity]
        if excess:
            print(f'  output pressure {len(excess)} chunks, IDs {excess[0][0]}..{excess[-1][0]}, '
                  f'raw excess {sum(e for _, e, _ in excess):.3f}s, '
                  f'allowing continuous drain {sum(max(0, e-d) for _, e, d in excess):.3f}s')
    if systems:
        latency = [s["latency"] for s in systems]
        print(f'  playing samples {len(systems)}, latency first/peak/last '
              f'{latency[0]:.3f}/{max(latency):.3f}/{latency[-1]:.3f}s, '
              f'thermal {dict(Counter(s["thermal"] for s in systems))}, '
              f'low power {sum(s["lowPower"] for s in systems)}, '
              f'late callbacks max {max(s["lateCallbacks"] for s in systems)}, '
              f'overloads max {max(s["overloads"] for s in systems)}')
        device = [s["gpuDevice"] for s in systems if "gpuDevice" in s]
        if device:
            print(f'  mean device GPU {mean(device):.1%}, '
                  f'mean eval occupancy {mean(s["gpuPrism"] for s in systems):.1%}')
        apps = Counter()
        observed = [s["gpuApps"] for s in systems if s.get("gpuApps")]
        for sample in observed:
            apps.update(sample)
        if observed:
            print("  app samples", len(observed), "top reported sums",
                  [(name, round(value, 2)) for name, value in apps.most_common(3)])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", nargs="+", type=Path)
    parser.add_argument("--window", nargs=2, metavar=("START", "END"),
                        help="ISO timestamps with UTC offset, end exclusive")
    parser.add_argument("--capacity", type=float, default=16, help="output ring seconds")
    args = parser.parse_args()
    if args.window:
        bounds = [datetime.fromisoformat(t) for t in args.window]
        if any(t.tzinfo is None for t in bounds) or bounds[0] >= bounds[1]:
            parser.error("supply ordered timestamps with offsets")
        start, end = [t.timestamp() * 1000 for t in bounds]
    for path in args.logs:
        rows = read_log(path)
        if not rows or rows[0].get("mode") != "studio":
            parser.error(f"{path} requires a Studio session header")
        print(path.name, rows[0]["rate"], "Hz")
        if args.window:
            span = end - start
            for label, lower in [("before", start-span), ("incident", start), ("after", end)]:
                summarize(label, [r for r in rows if lower <= r["time"] < lower+span], args.capacity)
        else:
            summarize("session", rows, args.capacity)


if __name__ == "__main__":
    main()
