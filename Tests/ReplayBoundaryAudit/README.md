# Offline Apple Music boundary audit

From this directory, use a bounded local time window in macOS unified logs.
The pipeline discards raw messages immediately. It reports only times, process
numbers and diagnostic flags. It does not open the audio device or control Music.

```sh
set -o pipefail
start='2026-12-18 10:00:00'
end='2026-12-20 14:14:00'
/usr/bin/log show --style ndjson \
  --start "$start" --end "$end" \
  --predicate "$(python3 extract.py --predicate)" |
  python3 extract.py --start "$start" --end "$end" | python3 audit.py
python3 -B -m unittest
```

Logs expire and the fields are version dependent. A missing row can mean
missing evidence. Local timestamps identify Music PlaybackEvents starts.
Duration is in seconds, and timing differences are in milliseconds.
A dash means unavailable.

* Fit a unit-speed origin by taking the median of log time minus Music
  playback position. Use the first delivery per distinct position. Exclude
  three seconds around start events because the next playhead can already
  have reset. Require a zero initial position, at least three samples
  spanning 15 seconds, an origin within three seconds of the event, and
  maximum absolute residual at most 150 ms. Report count, median absolute
  deviation and worst deviation. The estimate uses later samples offline.
* Match only unique Music starts and Prism transitions within three
  seconds of each other. The unskipped flag describes the incoming
  notification. Delay is Prism notification time minus fitted origin.
  Opening labels describe diagnostic events within four seconds.
* Interval error is time between notifications minus Music duration.
  End delay is the next notification time minus fitted origin minus
  duration. Both require a following unskipped notification from the same
  process. Neither reproduces ReplayPass's first moving AppleScript sample.
* Gap is the next fitted origin minus this fitted origin minus duration.
  Contiguous requires an absolute gap within 250 ms and a sample within
  15 seconds of the end. Terminal independently checks for a position
  within 150 ms of duration and of the fitted clock, with both that
  observation and predicted end within three seconds of the next start.
  These two counts overlap. Neither proves a natural transition, absence
  of a seek or a sample-accurate device boundary.

Music timestamps share a player clock. Their agreement measures internal
consistency. Wall-clock changes, log delivery delays, pauses, alternate
transitions and output latency can affect interpretation. Do not infer a
capture success rate from these filtered pairs.
