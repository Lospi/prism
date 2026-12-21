# Smart Cache validation · December 20, 2026

These results cover local Apple Silicon beta builds with service support and diagnostic logging. The [acceptance matrix](../SMART_CACHE.md#acceptance-matrix) separates offline selection, physical render timing and actual service playback. The [test guide](REPLAY.md) lists commands. No production catalog was migrated for the trials.

## Automated checks

- Catalog passed 250 checks. Format 1 fixtures covered failed staging and publication, retry, expiration, exclusions, pins, queued replacements and storage pressure. Keep an original catalog copy for rollback because older builds cannot read format 2.
- Integration passed 921 checks. Vault passed 14 checks outside the sandbox. The sandbox could not verify backup exclusion.
- Three isolated controller processes verified settings, bypass, exclusions and rebuild requests. The service, transport, skip and transition suites passed, including 30 simulated segues routed live.
- Both models retained separate local versions of a 264,600-frame FLAC. Cancellation left no published version. Renaming and reopening reused the content identity.
- The production pipeline on 100 eligible recordings selected 100/100 openings, 299/300 seeks and 299/300 round trips through 48 kHz. No incorrect offsets were observed. All 300 negative controls (wrong recording, silence and splice) remained live. Input required at p95 was 160 ms. These tests exclude hardware output and model load.
- The silent physical output harness passed 69 checks at 96 kHz. Instant Replay and blind entry each started in 128 ms. Continuous Playback started in 2,096 ms with the fixture buffer. The harness uses a test mixer and sends only silence to the hardware.

## Live checks

The first Inst HQ3 pass ran without underruns but discarded a 277-second capture. A position request took 576 ms and the old timestamp check classified the delay as a discontinuity. A separate short BS-RoFormer probe had no measurable output before it ended. Those attempts do not establish a cache hit.

The first revised build discarded stale playhead samples. On the Studio preset in Continuous Playback it committed 12,323,877 frames after the first full natural listen. Playback verified the saved version at the opening and again after a seek to 135 seconds. The pause and seek were deliberate. Output resumed roughly 10 seconds after the seek, consistent with the configured buffer. The next capture missed its opening when the first reading took 117 ms. The following build retries one stale position read immediately, without repeating player commands or extending the boundary deadline.

## Limitations

The six-second synthetic service fixture replayed all 264,600 frames bit-exactly on both the baseline and new beta without additional foreground inference. The initial comparison overlapped live processing and cannot establish a performance improvement. The silent harness and offline corpus do not establish live p95 latency, zero audible leakage or service-wide hit rates. Spotify desktop remains untested.

## Natural transitions and launch permissions

Two natural Apple Music transitions were confirmed by both playhead rollover and Prism events, with no recorded underrun. Two manual track changes were excluded. Music playback, EQ, shuffle and repeat were restored after the deliberate replay. The initial monitor restored the original app and settings and removed its temporary cache and key. When the original app relaunched, macOS requested Media Library permission again and the next preflight timed out. The revised app reads the transition preference off the main thread and keeps service caching inactive during the initial read. The build, signature and control tests passed. After macOS granted Media Library access, the revised beta launched with isolated storage and rendered Apple Music at 96 kHz. At the next song change a 190 ms query triggered a fresh 24 ms read. Prism verified the opening. The separate monitor reported an inconsistent outgoing position, so this boundary was excluded from the count. An AirPods route change later interrupted the capture and Music paused. No partial version was published.

After playback resumed on the built-in speakers, the revised beta completed the remaining 18 natural Apple Music transitions from 21:13 to 22:30 with Continuous Playback, BS-RoFormer Studio and Music transitions disabled. All 18 playhead rollovers corresponded to non-skip events. Prism logged no further output stops or underruns. Together with the first two transitions, this completes 20 across two builds. The logs do not measure audible gaps directly.

The 18 boundaries enclosed 17 full listens. Prism saved 12 (70.6%), rejected one for prolonged silence and invalidated four without a specific reason. The interrupted opening track and the song still playing at shutdown are excluded. The monitor restored the original app with processing and Continuous Playback off, removed the test cache and key, and left Music playing. macOS requested Media Library permission again for the restored build.

## Quiet baseline comparison

With live processing off, one six-second synthetic BS-RoFormer Responsive trial per build produced identical saved stems and no foreground inference on replay. Both received 200 ms of input before returning cached audio. Baseline and revised offline selection took 4.91 ms and 3.50 ms respectively. Capture including storage took 9.96 s and 12.94 s. The entire process used 2.27 and 1.93 CPU seconds respectively, with peak memory footprints of 4.70 and 4.60 GB. Single observations cannot establish a trend. The trial did not measure GPU utilization or physical playback latency.

## Missed position polls · follow-up

The four invalidations coincided with missing position requests. The surrounding readings advanced normally across gaps of 2.017, 2.015, 2.015 and 2.000 seconds. The original logs cannot distinguish an empty process lookup from other preflight failures.

The revised beta skips an empty process lookup without advancing the last confirmed sample. A denied Automation request cancels the pass. The 2.5-second continuity limit still applies. The first cancellation cause is logged separately from the storage outcome.

All four recorded histories remained valid through the next reading in offline replay. Forced cancellation, a one-second seek and an additional second of missing evidence each invalidated all four controls. Run `Tests/MusicTransitions/run.sh` for the compact regression fixtures. These checks establish continuity at the missed poll, not a successful end-of-song save. The live results above predate this change.

## Studio recovery after a skip

Run `Tests/LiveBufferPolicy/run.sh` for synthetic and recorded timing fixtures. For a 96 kHz Studio performance log recorded in Instant Replay mode, use `Tests/LiveBufferPolicy/run.sh /path/to/perf.jsonl --instant`. The log simulation estimates idle time from completed chunks. It cannot account for discarded work absent from the log.

The December 21 session had two slow model calls before a series of jumps. The simulated wait for live audio dropped from 12.053 to 11.680 seconds with no stalls. Discarding all history yielded 8.779 seconds on the short fixture but stalled under both a later GPU spike and sustained pressure. The guarded policy passed both traces at 44.1, 48 and 96 kHz. These are callback simulations. Physical playback timing still needs confirmation.
