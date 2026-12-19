#!/usr/bin/env python3
"""Build with scripts/replay-local.sh --player-probe first. Uses a paused desktop track."""
import os
import pty
import re
import select
import subprocess
import sys
import time
import uuid

APP = ".build/player-probe/Prism.app/Contents/MacOS/Prism"
versions = "--versions" in sys.argv
audible = "--audible" in sys.argv
reverse = "--reverse" in sys.argv
if (len(sys.argv) < 2 or sys.argv[1] not in ("music", "spotify")
        or any(arg not in ("--versions", "--reverse", "--opening", "--audible") for arg in sys.argv[2:])):
    sys.exit("Usage: Tests/ReplayPlayers/run.py music|spotify [--versions] [--reverse] [--opening] [--audible]")

spotify = sys.argv[1] == "spotify"
player = "Spotify" if spotify else "Music"
source = "com.spotify.client" if spotify else "com.apple.Music"
identifier = "id" if spotify else "persistent ID"
uid = str(uuid.uuid4())


def ask(command):
    script = f'tell application "{player}" to {command}'
    return subprocess.check_output(["osascript", "-e", script], text=True, timeout=10).strip()


def current():
    return ask(identifier + " of current track as string")


def command(mode):
    consent = "-replay." + ("spotify" if spotify else "music") + "ConsentV1"
    return [APP, uid, mode, source, "-replay.enabled", "YES", consent, "YES"] + (["--reverse"] if reverse else []) + (["--audible"] if audible else [])


def run(mode):
    # A terminal keeps Swift output line-buffered so playback starts only after tap setup.
    master, slave = pty.openpty()
    proc = subprocess.Popen(command(mode), stdout=slave, stderr=slave)
    os.close(slave)
    data = b""

    def drain():
        nonlocal data
        if select.select([master], [], [], 0.1)[0]:
            try:
                part = os.read(master, 65536)
            except OSError:
                return
            if not part:
                return False
            data += part
            for line in part.decode(errors="replace").splitlines():
                if line.startswith(("SyncDiag", "CaptureDiag", "Initial", "READY", "Model", "Underruns", "Verified", "active=", "Entries", "Probe failed", "No Core")):
                    print(line[:640] if line.startswith("CaptureDiag") else line[:220], flush=True)
            return True

    try:
        end = time.monotonic() + 40
        while proc.poll() is None and b"READY" not in data and time.monotonic() < end:
            drain()
        if b"READY" not in data or proc.poll() is not None:
            drain()
            print("Setup failed", proc.poll(), flush=True)
            return False
        if current() != track or ask("player state as string") != "paused":
            return False
        try:
            ask(f"set player position to {start}")
            if abs(float(ask("player position")) - start) > 0.5:
                print("Seek failed", mode, flush=True)
                return False
            ask("play")
            seconds = {"create": 13, "alternate": 13, "switchBack": 8, "reopen": 8, "verify": 8, "transition": 8}
            end = time.monotonic() + (seconds[mode] if versions else (10 if mode == "create" else 7))
            while proc.poll() is None and time.monotonic() < end:
                drain()
            if current() != track:
                return False
            elapsed = float(ask("player position")) - start
            print(mode, "player advanced", round(elapsed, 2), flush=True)
        finally:
            if current() == track:
                ask("pause")
                ask(f"set player position to {position}")
        end = time.monotonic() + 30
        while proc.poll() is None and time.monotonic() < end:
            drain()
        # A fast exit can leave several terminal reads queued behind the last callback.
        while drain():
            pass
        print(mode, "exit", proc.poll(), flush=True)
        if mode == "transition":
            if b"SyncDiag crossfade" not in data:
                print("No verified crossfade", flush=True)
                return False
            # A blend after an IO restart does not establish continuous output.
            # Flag gaps longer than the entire 30 ms blend for inspection.
            gap = re.search(rb"SyncDiag output gap ms ([0-9.]+)", data)
            if not gap or float(gap[1]) > 30:
                print("Transition continuity unverified: missing signal or gap exceeds 30 ms", flush=True)
                return False
        if audible and b"Underruns 0" not in data and mode != "transition":
            print("Audible pass did not confirm zero underruns", flush=True)
            return False
        return proc.poll() == 0 and elapsed >= 4
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait()
        os.close(master)


track = current()
if not track or ask("player state as string") != "paused":
    sys.exit("Select a paused track before running this test.")
position = float(ask("player position"))
duration = float(ask("duration of current track")) / (1000 if spotify else 1)
start = min(max(position, 1), duration - 30) if versions else min(position, duration - 15)
if versions and (position < 3 or "--opening" in sys.argv) and duration >= 30:
    start = 0.0
if start < 0:
    sys.exit("Track too short")
try:
    success = run("create") and run("reopen")
    if versions and success:
        success = run("alternate") and run("verify") and run("switchBack")
        if audible and success:
            success = run("transition")
finally:
    subprocess.run(command("cleanup"), check=True, timeout=15)
    restored = (current() == track and ask("player state as string") == "paused"
                and abs(float(ask("player position")) - position) < 0.1)
    print("Restored", restored, flush=True)
sys.exit(0 if success and restored else 1)
