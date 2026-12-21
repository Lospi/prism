"""Compare independent Music progress observations and Prism notifications."""
import datetime
import json
import statistics
import sys


def fit(samples):
    # Retain first delivery of a duplicated player timestamp.
    first = {}
    for t, _, p in samples:
        if p > 0.02:
            first.setdefault(p, t)
    if len(first) < 3 or max(first) - min(first) < 15:
        return None
    origins = [t - p for p, t in first.items()]
    origin = statistics.median(origins)
    deviations = [abs(t - origin) for t in origins]
    return origin, len(origins), statistics.median(deviations), max(deviations)


def audit(events):
    events = sorted(set(map(tuple, events)))
    starts = [e for e in events if e[1] == "start"]
    changes = [e for e in events if e[1] == "transition"]
    tracks = []
    for i, (stamp, _, duration, initial) in enumerate(starts):
        stop = starts[i + 1][0] if i + 1 < len(starts) else float("inf")
        # A playhead can reset before the next PlaybackEvents announcement.
        samples = [e for e in events if e[1] == "sample" and
                   stamp + 3 < e[0] < min(stop - 3, stamp + duration + 3)]
        fitted = fit(samples)
        if initial or not fitted or abs(fitted[0] - stamp) > 3 or fitted[3] > .15:
            tracks.append(None)
            continue
        candidates = [e for e in changes if abs(e[0] - stamp) <= 3]
        notice = candidates[0] if len(candidates) == 1 else None
        if notice and sum(abs(s[0] - notice[0]) <= 3 for s in starts) != 1:
            notice = None
        tracks.append((stamp, duration, fitted, notice, max(e[2] for e in samples)))
    for i, track in enumerate(tracks):
        if not track:
            continue
        stamp, duration, fitted, notice, latest = track
        origin, size, mad, worst = fitted
        label = datetime.datetime.fromtimestamp(stamp).strftime("%m-%d %H:%M:%S.%f")[:-3]
        row = dict(start=label, duration=duration, n=size, mad=mad, worst=worst)
        if i + 1 < len(starts):
            stop = starts[i + 1][0]
            # Independent check for a final Music position near the duration,
            # even when the following song lacks enough data for its own fit.
            row["terminal"] = abs(stop - origin - duration) <= 3 and any(
                kind == "sample" and abs(t - stop) <= 3 and abs(data[0] - duration) <= .15
                and abs(t - data[0] - origin) <= .15
                for t, kind, *data in events
            )
        if notice:
            t, _, pid, continuous = notice
            row.update(pid=pid, unskipped=continuous, delay=t - origin)
            opening = [e[1] for e in events if t <= e[0] < t + 4
                       and e[1] in ("ambiguous", "unverified", "provisional")]
            if opening:
                row["opening"] = ",".join(opening)
        if i + 1 < len(tracks) and tracks[i + 1]:
            _, _, next_fit, following, _ = tracks[i + 1]
            gap = next_fit[0] - origin - duration
            row.update(gap=gap, contiguous=abs(gap) <= .25 and abs(duration - latest) <= 15)
            if notice and following and following[2] == pid and following[3]:
                row.update(interval_error=following[0] - t - duration, end_delay=following[0] - origin - duration)
        yield row


def report(events):
    rows = list(audit(events))
    fields = "start pid unskipped duration n mad worst delay interval_error end_delay gap contiguous terminal opening".split()
    print(*fields)
    for row in rows:
        print(*(round(row[k]*1000, 1) if k in row and 5 <= j <= 10 else row.get(k, "-")
                for j, k in enumerate(fields)))
    print("Music terminal samples near duration", sum(bool(r.get("terminal")) for r in rows))
    matched = [r for r in rows if r.get("contiguous")]
    print("Contiguous Music pairs", len(matched))
    paired = [r for r in matched if "end_delay" in r]
    print("Also paired with Prism", len(paired))
    for pid in sorted({r["pid"] for r in paired}):
        group = [r for r in paired if r["pid"] == pid]
        print(pid, len(group), "absolute terminal delay >250 ms", sum(abs(r["end_delay"]) > .25 for r in group))


if __name__ == "__main__":
    report([json.loads(line) for line in sys.stdin])
