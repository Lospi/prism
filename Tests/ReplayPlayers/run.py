#!/usr/bin/env python3
"""Build with scripts/replay-local.sh --services --player-probe first.

Pause the final track (30 seconds or longer) with nothing queued after it.
Turn off autoplay, repeat and shuffle. Confirm this with --last-track because
the player scripting interfaces cannot verify Up Next or autoplay. Leave the
player untouched during the test. Each model plays the whole track once.
The probe never rebuilds queues. If the player clears the current item when
it ends, restoration and subsequent passes cannot proceed.
"""
import math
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
switch_only = "--switch-only" in sys.argv
audible = "--audible" in sys.argv
if switch_only and (not versions or not audible):
    sys.exit("--switch-only requires --versions --audible")
reverse = "--reverse" in sys.argv
if (len(sys.argv) < 2 or sys.argv[1] not in ("music", "spotify")
        or any(arg not in ("--last-track", "--versions", "--reverse", "--opening", "--audible", "--switch-only") for arg in sys.argv[2:])):
    sys.exit("Usage: Tests/ReplayPlayers/run.py music|spotify --last-track [--versions] [--reverse] [--opening] [--audible [--switch-only]]")
if "--last-track" not in sys.argv:
    sys.exit(__doc__)

spotify = sys.argv[1] == "spotify"
player = "Spotify" if spotify else "Music"
source = "com.spotify.client" if spotify else "com.apple.Music"
identifier = "id" if spotify else "persistent ID"
uid = str(uuid.uuid4())


def ask(command):
    script = f'tell application "{player}" to {command}'
    return subprocess.check_output(["osascript", "-e", script], text=True, timeout=10).strip()


def current():
    try:
        return ask(identifier + " of current track as string")
    except subprocess.CalledProcessError:
        return None


def sequential():
    repeat = "repeating" if spotify else "song repeat as string"
    shuffle = "shuffling" if spotify else "shuffle enabled"
    return ask(repeat) == ("false" if spotify else "off") and ask(shuffle) == "false"


def restored():
    return (current() == track and ask("player state as string") == "paused"
            and abs(float(ask("player position")) - position) < 0.1)


def restore():
    if current() != track:
        return False
    ask("pause")
    # Music can finish pausing after the first position write.
    for _ in range(5):
        if current() != track:
            return False
        if ask("player state as string") == "paused":
            ask(f"set player position to {position}")
            time.sleep(0.15)
            if restored():
                return True
        time.sleep(0.1)
    return False


def command(mode):
    consent = "-replay." + ("spotify" if spotify else "music") + "ConsentV1"
    play_output = audible and (not switch_only or mode == "transition")
    return [APP, uid, mode, source, "-replay.enabled", "YES", consent, "YES"] + (["--reverse"] if reverse else []) + (["--audible"] if play_output else [])


def run(mode):
    full = mode in ("create", "alternate")
    start = 0.0 if full or mode == "early" else replay_start
    # A terminal keeps Swift output line-buffered so playback starts only after tap setup.
    master, slave = pty.openpty()
    proc = subprocess.Popen(command(mode), stdout=slave, stderr=slave)
    # Keep the slave open until the final drain. macOS can discard unread
    # terminal output on the last slave close when a probe exits quickly.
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
        if not sequential() or not restored():
            return False
        try:
            ask(f"set player position to {start}")
            if abs(float(ask("player position")) - start) > 0.1 or current() != track:
                print("Seek failed", mode, flush=True)
                return False
            ask("play")
            began = time.monotonic()
            end = began + (duration + 35 if full else 10 if mode == "early" else 8)
            while proc.poll() is None and time.monotonic() < end:
                drain()
            if current() != track:
                return False
            if full:
                # The player may reset its position at the natural end. Swift
                # independently checks the complete entry after draining.
                elapsed = time.monotonic() - began
                if elapsed < duration - 1 or ask("player state as string") not in ("paused", "stopped"):
                    print("Natural end not observed", mode, flush=True)
                    return False
                print(mode, "pass seconds including drain", round(elapsed, 2), flush=True)
            else:
                elapsed = float(ask("player position")) - start
                print(mode, "player advanced", round(elapsed, 2), flush=True)
        finally:
            did_restore = restore()
        end = time.monotonic() + 30
        while proc.poll() is None and time.monotonic() < end:
            drain()
        # A fast exit can leave several terminal reads queued behind the last callback.
        while drain():
            pass
        print(mode, "exit", proc.poll(), flush=True)
        if mode == "transition":
            if b"SyncDiag crossfade live handoff complete" not in data:
                print("No verified crossfade", flush=True)
                return False
            # Use the longest interval between audible callbacks across the entire pass.
            # Flag gaps longer than the entire 30 ms blend for inspection.
            gap = re.search(rb"SyncDiag output gap ms ([0-9.]+)", data)
            if not gap or float(gap[1]) > 30:
                print("Transition continuity unverified: missing signal or gap exceeds 30 ms", flush=True)
                return False
        if audible and not switch_only and b"Underruns 0" not in data and mode != "transition":
            print("Audible pass did not confirm zero underruns", flush=True)
            return False
        return did_restore and proc.poll() == 0 and elapsed >= 4
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait()
        os.close(slave)
        os.close(master)


if subprocess.check_output(["osascript", "-e", f'application "{player}" is running'],
                           text=True, timeout=10).strip() != "true":
    sys.exit("Open the desktop player and pause the final track before testing.")
track = current()
if not track or ask("player state as string") != "paused":
    sys.exit("Select a paused track before running this test.")
if not sequential():
    sys.exit("Disable repeat and shuffle before testing.")
position = float(ask("player position"))
duration = float(ask("duration of current track")) / (1000 if spotify else 1)
if not math.isfinite(duration) or duration < 30 or not 0 <= position < duration:
    sys.exit("Choose a track at least 30 seconds long with a valid paused position.")
replay_start = 0.0 if "--opening" in sys.argv else duration / 2
try:
    success = run("early") and run("create")
    if switch_only:
        success = success and run("alternate")
    else:
        success = success and run("reopen")
    if versions and success and not switch_only:
        success = run("alternate") and run("verify") and run("switchBack")
    if versions and audible and success:
        success = run("transition")
        if success:
            reverse = not reverse
            success = run("transition")
finally:
    subprocess.run(command("cleanup"), check=True, timeout=15)
    did_restore = restored()
    print("Restored", did_restore, flush=True)
sys.exit(0 if success and did_restore else 1)
