"""Stream macOS log show NDJSON into timing-only JSONL. No raw messages retained."""
import argparse
import datetime
import json
import re
import sys

PREDICATE = '''(process == "Music" AND (
(category == "Playback" AND eventMessage CONTAINS "playbackTimeDidChange") OR
(category == "PlaybackEvents" AND eventMessage CONTAINS "initialPosition:"))) OR
(process == "Prism" AND (category == "capture" OR eventMessage BEGINSWITH "track transition, skipped"))'''


def extract(record):
    msg = record.get("eventMessage", "")
    category = record.get("category")
    if category == "Playback":
        match = re.search(r"timeStamp:time:(\d+\.\d+)s", msg)
        if match:
            return ["sample", float(match[1])]
    elif category == "PlaybackEvents":
        match = re.search(r"duration: ([\d.]+); initialPosition: ([\d.]+)", msg)
        if match:
            return ["start", *map(float, match.groups())]
    elif category == "capture":
        if "without a unique buffered onset" in msg:
            return ["ambiguous"]
        if "without a verified buffered opening" in msg:
            return ["unverified"]
        if "Verified provisional" in msg:
            return ["provisional"]
        match = re.fullmatch(r"Service replay capture: ([a-zA-Z]+)", msg)
        if match:
            return ["result", match[1]]
    elif msg.startswith("track transition, skipped "):
        return ["transition", record["processID"], msg.endswith("false")]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--predicate", action="store_true")
    parser.add_argument("--start", type=datetime.datetime.fromisoformat)
    parser.add_argument("--end", type=datetime.datetime.fromisoformat)
    args = parser.parse_args()
    if args.predicate:
        print(PREDICATE)
    else:
        for line in sys.stdin:
            record = json.loads(line)
            event = extract(record)
            if event:
                stamp = datetime.datetime.strptime(record["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z")
                if args.start and stamp.timestamp() < args.start.timestamp():
                    continue
                if args.end and stamp.timestamp() >= args.end.timestamp():
                    continue
                print(json.dumps([stamp.timestamp(), *event]))
