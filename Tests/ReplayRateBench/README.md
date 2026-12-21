# Replay sample-rate benchmark

Run `Tests/ReplayRateBench/run.sh` on macOS. It compiles Prism’s production
`StreamResampler` and `RingBuffer` with optimization. It uses synthetic
signals and does not start Prism or open an audio device.

The input case converts stereo 20 ms blocks to 44.1 kHz and returns planar
arrays. The output case converts one-second 44.1 kHz blocks to a ring with
14 channels (six stereo stems and one stereo mix). The harness drains the ring
after each write. Each trial processes 120 seconds of synthetic audio after
two seconds of warm-up. The benchmark alternates test order across five trials
and reports medians. Thread CPU time covers the calling thread. Wall time
determines throughput as audio seconds processed per elapsed second.

The following measurements come from one arm64 macOS 27.3 run.

| Path | Device rate | Thread CPU (ms) | Wall throughput (× real time) | Converter PCM payload (bytes) |
| --- | ---: | ---: | ---: | ---: |
| Stereo input | 48 kHz | 50.43 | 2,367.4 | 16,784 |
| Stereo input | 96 kHz | 45.93 | 2,605.5 | 24,464 |
| 14-channel output | 48 kHz | 327.80 | 364.3 | 5,171,936 |
| 14-channel output | 96 kHz | 640.89 | 186.6 | 7,859,936 |

PCM payload is calculated from the production input and output capacities,
including the 256-frame output margin. It excludes converter internals,
planar arrays and allocation overhead. The CSV reports the benchmark output
ring payload separately. For the six-stem streaming configuration, live
rings have 14 seconds of stereo input and 16 seconds of 14-channel output.
With the additional two seconds of Apple Music replay history, their combined
Float payload is 46.875 MiB at 48 kHz and 93.75 MiB at 96 kHz. This is a
capacity calculation, independent of actual resident or locked memory.

The block sizes are controlled benchmark inputs. Live block sizes and
scheduling vary. The benchmark excludes model inference, Core Audio
callbacks, matching, playback routing and device behavior. It does not
measure sound quality, latency, glitches or whole-app CPU use.
