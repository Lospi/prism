# Studio live performance audit

Run from the repository root with Python 3.9+ against the original local
performance logs. No audio, app launch or third-party packages are required.
The logs can contain process names and device information. Keep them local.

```sh
logs="$HOME/Library/Logs/Prism"
python3 Tests/ReplayPerformanceAudit/audit.py \
  --window 2026-12-20T13:57:20-03:00 2026-12-20T13:59:14-03:00 \
  "$logs"/perf-20261220-134756-*.jsonl
python3 Tests/ReplayPerformanceAudit/audit.py \
  "$logs"/perf-20261220-094448-*.jsonl "$logs"/perf-20261220-104419-*.jsonl \
  "$logs"/perf-20261219-191005-*.jsonl
```

The window selects completed chunks by timestamp, excludes the end and
adds adjacent windows of equal duration. Work includes the full recorded
duration of each selected chunk, including any portion before the window.
Use single-mode Studio sessions with individual chunk records. The output
capacity assumption is 16 seconds for the incident build. Use `--capacity`
if analyzing another ring size.

## 20 December 2026, Music, Studio, 96 kHz

| 114 s window (UTC−03) | Chunks | Median MLX eval | Work / emitted audio | Peak backlog | Underrun events | Last reported delay |
|---|---:|---:|---:|---:|---:|---:|
| 13:55:26 | 38 | 2.085 s | 83.44 / 114.10 s | 0 s | 0 | 10.000 s |
| 13:57:20 | 16 | 7.270 s | 114.73 / 65.54 s | 45.369 s | 14 | 59.577 s |
| 13:59:14 | 43 | 2.271 s | 101.98 / 162.79 s | 48.021 s | 0 | 59.577 s |

MLX evaluation accounted for 98.3% of incident work. Even with steps
extended to 4.25 s, the worker produced only 0.57 s of audio per second
of work. Extra startup buffering alone would buy time during such a deficit.
The 127 playing samples showed fair thermal state, low power mode off,
zero late callbacks and zero overloads. An overload event followed at
14:00:51. The recorder omits samples while playback is stopped.

Mean sampled device GPU utilization was 98.8%. Prism's 97.3% measures
elapsed time inside MLX evaluation, including waits. These quantities
cannot establish exclusive GPU use or identify the cause of the slowdown.
Other app samples are sparse. The script prints sums of reported fractions
to rank processes within a window, which cannot be compared as percentages.

For comparison, the same day's 10:44:19 Studio session at 96 kHz ran 922
chunks with median eval 1.611 s and no underrun events. The 09:44:48
session at 96 kHz had two events in 254 chunks and median eval 1.770 s.
The previous day's 19:10:05 Studio session at 48 kHz had zero events in
679 chunks and median eval 1.711 s. These were uncontrolled observations.
They do not isolate sample rate, competing load, or a Replay regression.

## Accounting in the incident build

- **Input.** LiveEngine drains its 14 s input ring into StreamingSeparator.
  Chunk backlog is model audio pending beyond lookahead, crossfade and the
  emitted block. It can exceed ring capacity. Peak chunk work was 8.724 s.
  For each adjacent pair, compare the change in backlog plus the new
  emission to elapsed time between estimated starts (completion less work).
  The largest absolute discrepancy was 0.0187 s during the incident.
  This argues against seconds of input loss. The estimate requires continuous
  input and an unchanged plan. Pauses, resets, unmeasured work, clock changes
  and resampling prevent frame-level verification.
- **Output.** LiveEngine recorded headroom before StreamResampler converted
  each block. RingBuffer.write limited writes to free space. In the next
  114 s, 24 chunks had headroom plus emitted duration above 16 s. Summed
  positive excess was 39.326 s, or 38.505 s subtracting per-block output
  conversion time before clipping each excess at zero. This suggests major
  output truncation. Neither figure is an exact loss count or a bound.
  Callback timing, actual converted frames and accepted writes were unlogged.
- **Delay.** LiveEngine.stats used fed minus played frames divided by rate.
  Input rejected at the ring can still count as fed. Discarded output never
  increments played frames. By 14:00:20 chunk 248 had zero model backlog
  while reported delay remained 59.577 s. That counter cannot establish
  audible delay after loss. Confirm with accepted and discarded frame counts
  on both rings and an independent source-to-output alignment measurement.

## Reproduce output capacity pressure

From the repository root, run the following with the same 96 kHz Studio log.

```sh
mkdir -p .build
swiftc -O -DPRISM_REPLAY_AUDIT Prism/Sources/Audio/RingBuffer.swift \
  Tests/ReplayPerformanceAudit/main.swift -o .build/audit-ring
.build/audit-ring < "$HOME"/Library/Logs/Prism/perf-20261220-134756-*.jsonl
```

The harness resets occupancy to each measured pre-write value, then pushes
a silent block into the production ring. Across 582 chunks this reproduced
40.18 seconds rejected with no concurrent drain and 38.93 seconds with
continuous drain during output resampling. Those are two simulations.
The original log lacks actual write sizes and concurrent read positions.
No music is read or played.
