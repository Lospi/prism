# Instant Replay verification

The [design](../INSTANT_REPLAY.md) defines the release gates. Both service preferences start off and require separate consent in the service beta. The test source supplies explicit start and end boundaries. A Now Playing notification cannot supply either guarantee.

## Standalone checks

Run from the repository root on macOS with Xcode selected.

```sh
Tests/ReplayCatalog/run.sh
Tests/ReplayVault/run.sh
Tests/ReplayVault/run.sh --bench
Tests/ReplayIntegration/run.sh
Tests/ReplayMatcher/run.sh
Tests/ReplayKeychain/run.sh
```

The catalog suite isolates manifest behavior with a test vault. Integration uses the production encrypted vault, catalog, writer, matcher and reader with temporary storage and ephemeral keys. The matcher generates deterministic synthetic signals. Its exit code checks for wrong matches. Read rejection and ambiguity counts separately. The matcher reports computation time after receiving a query, which excludes the time required to collect audio.

## Model and mixer checks

Regenerate the project with XcodeGen from Prism/project.yml and add `PRISM_REPLAY=PRISM_REPLAY` to the Release xcodebuild invocation. Use the executable inside the built app with the relevant weights installed.

```sh
Prism --replay-test --paced
Prism --replay-test --hq3 --paced
Prism --replay-test --paced --blind --evict
Prism --replay-test --paced --continuous
Prism --replay-test --upgrade --paced
Prism --replay-test --file "/path/to/authorized.wav"
```

The default six-second fixture uses a chirp and noise. The first pass runs separation and writes encrypted chunks. The second checks stem hashes and the incoming Original channels. The paced probe drives the mixer through a simulated 44.1 kHz device with 441-frame callbacks. It checks mute and restore, compares samples outside fades and measures process CPU and additional foreground inference. Continuous Playback deliberately retains model buffering. The upgrade check requests Studio while replaying Responsive and requires a completed replacement. Power or thermal policy may defer it.

## Local observations on 17 December 2026

Apple M1 Pro, unsigned arm64 Release, one six-second synthetic track, warm reads immediately following capture, 44.1 kHz. Each row is a single run. The CPU figure covers the entire process during paced playback and excludes initial separation and the separate upgrade pass.

| Replay check | First output | CPU as a fraction of one core | Underruns | Wrong frames after fade |
| --- | ---: | ---: | ---: | ---: |
| BS-RoFormer SW Responsive | 100 ms | 1.21% | 0 | 0 |
| Inst HQ3 | 100 ms | 0.95% | 0 | 0 |
| Responsive with Continuous Playback | 3,250 ms | 0.96% | 0 | 0 |
| After Responsive to Studio replacement | 100 ms | 1.20% | 0 | 0 |

Both model probes returned bit-identical stems and aligned Original audio across 264,600 frames. Each checked 43,659 muted frames and recorded zero additional foreground inference during paced replay. The fixture also exercised relocking after seeks and repeats, fallback with all mismatched samples intact, Process Live, an interrupted rebuild and a second source using the same track ID.

Catalog passed 47 checks, vault passed 14 and integration passed 916. The original limiter test accepted 49 of 100 excerpts. A second run that guaranteed limiting at 40% of peak exposed 55 acceptances. Reference format 2 adds a peak per hop to compare the peak-to-RMS ratio at matching positions. The suite requires rejection at both 25% and 40% of peak and with a limiter applied to the loudest 5% of samples.

### Matcher observations

The 100-recording synthetic run covered 68 minutes of generated material. The matcher reported zero hard failures, including zero acceptances in 300 soft-limiter and 400 stronger limiter challenges. Of 300 one-second clean global queries, 274 matched, 24 were ambiguous and two were rejected. Of 100 one-second resampled queries, 46 matched, 11 were ambiguous and 43 were rejected. Two stale hints picked different positions with identical audio. Continue to verify each block after locking. At 30 minutes the reference occupied 16.12 MiB and global search took 15.27 ms at P95 after collecting one second of audio.

## Outstanding acceptance work

- Validate approved source boundaries and transitions in a signed app with device-only Keychain access. No subscription capture can be promoted from metadata alone.
- Measure end-to-end cold and warm startup, seeks, memory, energy and capture overhead on long and short recordings with physical devices. The 100 clips below cover matcher timing only.
- Exercise route changes, crossfades, long mixed playlists, extended idle release, battery and thermal limits, and VoiceOver. Check both service permissions independently before any rollout.

## Deletion and signing

The integration suite now has 921 checks. Confirmed Clear All removes the dedicated replay directory, including inaccessible files, without opening the Keychain. The tests simulate a wrong key, delete twice and reopen an empty store. Automatic recovery never wipes an unreadable store. Source-specific deletion still requires a readable manifest.

The default Keychain harness tests refusal when a signed probe lacks authorization. A refusal does not verify persistence. For a positive test, supply a matching local macOS provisioning profile with `Tests/ReplayKeychain/run.sh --profile /path/to/App.provisionprofile`. The test uses isolated service and account names. A signed replay build must also select `CODE_SIGN_ENTITLEMENTS=Resources/PrismReplay.entitlements` and a profile authorizing that app's access group. Ordinary builds keep their existing entitlements.

On this Mac, `Tests/ReplayKeychain/run.sh --diagnose-local` exercised ad hoc, Apple Development and Developer ID signing. With the ordinary entitlements, the vault returned `errSecMissingEntitlement` (−34018) without creating a directory or a fallback key. With a restricted access group and no matching profile, macOS terminated the probes at launch. None of the nine local macOS profiles matched Prism. Two explicitly isolated probes signed under other installed app identities verified device-only Keychain persistence, concurrent initialization and cleanup. This verifies the vault implementation only. Neither profile authorizes Prism. Run `Tests/ReplayKeychain/run.sh --auto-profile` for the local beta identity or add `--bundle-id com.mattfalconer.Prism` for the upstream identity. Automatic selection requires a matching app ID or covering macOS wildcard and exits before signing if neither is usable. The Prism-specific provisioned test remains open.

## Real recordings and service review, 18 December 2026

The local matcher corpus uses 100 distinct 30-second clips from the [Free Music Archive dataset](https://github.com/mdeff/fma) by Defferrard et al. The [metadata](https://github.com/mdeff/fma#data) identifies 85 Attribution recordings, ten public domain and five CC0. The downloader records artist, title, track ID, license label and genre in the local credits.json. Audio stays under the ignored build directory. The selection spans electronic, experimental, folk, hip-hop, instrumental, international, pop and rock.

Run from the repository root with Python 3, curl, ffmpeg, Xcode and about 1.5 GB free.

```sh
python3 Tests/ReplayCorpus/fetch.py .build/corpus
Tests/ReplayCorpus/run.sh .build/corpus
```

The harness checks the opening and three independent positions per recording, then repeats those positions after a 48 kHz round trip. It adds query duration to measured search time, including prior attempts. It excludes disk lookup, output buffering and device latency. The baseline matched 100 openings, 299 of 300 blind seeks, and 284 of 300 round trips. No wrong positions or wrong songs were accepted. The baseline blind-seek P95 was 253 ms.

With the shorter search window and updated sample-rate handling, 100 of 100 openings matched. Both the direct and converted paths found 299 of 300 positions, with 298 within 150 ms on each path. Each path declined one query. The successful P95 was 100.3 ms for openings, 125.1 ms for blind seeks and 125.2 ms after conversion. There were zero incorrect positions and zero matches on 300 different-recording challenges. The harness checks unique decoded samples and rejects regressions below the original corpus coverage rounded down to whole percentages.

The model probe used “keep the money” by epsilon not (FMA 114556, Attribution) at half gain, decoded to stereo 44.1 kHz Float32. BS-RoFormer SW and Inst HQ3 both reproduced 1,323,119 frames with bit-identical stems and exact Original audio. The decoded clip supplies known boundaries. A track notification cannot certify source offsets or a clean ending.

Use `--replay-test --paced --evict` to exercise memory-pressure eviction during playback and lazy model reload. Use `--replay-test --overhead` for four timed passes per arm after warmup, including the final writer drain. Add `--hq3` for Inst HQ3.

On the six-second synthetic fixture, capture added 0.29% elapsed processing time for BS-RoFormer and 0.29% for HQ3 across four runs per mode. These are local observations with warm models. Synchronous BS-RoFormer teardown caused one underrun. After moving teardown to a utility queue, two BS-RoFormer runs and one HQ3 run each started at 100 ms with zero underruns, wrong frames or additional foreground inference. Process CPU during playback ranged from 1.88% to 2.83% of one core. Sampled process footprint increased by up to 1.68 MB during the short offline reads. The samples exclude the earlier model load and cannot bound peak memory for a long recording. One reload including the first inference took 1.71 s for BS-RoFormer and 55 ms for HQ3.

The paced `--blind --evict` test starts 44,137 frames into the synthetic recording without position metadata. Both models started at 5,292 frames (120 ms) plus 1.7–2.1 ms for a warm candidate open. Neither run had wrong frames, underruns or extra inference. The test checks the 3 ms drain fade and trailing silence on the partial last callback. It simulates the device clock and does not measure speaker latency.

[Apple Media Services terms in Brazil](https://www.apple.com/br/legal/internet-services/itunes/br/terms.html) restrict automated copying and analysis. [Spotify's Brazilian user guidelines](https://www.spotify.com/br-pt/legal/user-guidelines/) restrict copying and recording except where expressly permitted. No separate authorization was identified. The private beta exposes opt-in controls for permitted listening. Do not infer service authorization or exact source boundaries from these tests.

## Physical output and recovery, 18 December 2026

Run `Tests/ReplayDevice/run.sh` with the default output active. This standalone test drives CoreAudio output callbacks with a synthetic eight-second fixture. It uses the production replay pipeline, ring and resamplers, a test mixer mirroring LiveEngine, and no inference. All hardware buffers stay silent. The test leaves the default output, sample rate and buffer size unchanged.

The built-in MacBook Pro output ran at 96 kHz with 512-frame buffers. The device reported another 17.48 ms of output latency. The last run passed 69 checks with one finding. Known startup took 106.7 ms, blind entry at 4.5 s took 128 ms and Continuous Playback took 2,074.7 ms. During ordinary replay the process used 1.64% of one core. RSS grew 93.8 MB including locked rings and test buffers. This is a single-device sample.

The original 60 ms verification window could combine with a short tail to exceed the startup buffer. The pipeline now overlaps verified input for the last spectral check and renders each frame once. Ordinary playback, hold/resume and a clean mid-track entry recorded zero underruns. After a failed verification window, the verifier also searches a fresh suffix following that window and 10 ms of guard audio. It discards the prefix only after a unique same-entry match confirms a jump over 100 ms and the cached render succeeds. If verification fails, intact pending samples go to live separation after 500 ms. The harness has no live separator, so it cannot time the return of audible output in that case. A clean seek and a mixed verification window have different recovery times.

The full synthetic matcher run passed with zero hard failures. It rejected all 700 limiter challenges. One-second resampled queries improved from 46 to 87 correct out of 100, with 11 ambiguous and two rejected. At 120 ms, 88 resampled queries matched, seven were ambiguous and five were rejected. Two stale hints still selected different occurrences of identical audio. The 30-minute reference used 16.12 MiB. A 120 ms global search took 7.25 ms at P95 after collection and returned 28 correct positions in 40 trials, with nine ambiguous. The 30-second real clip result does not generalize to every long recording.

### Paced model playback with a real excerpt

Both models also ran the FMA 114556 fixture through the production mixer with `--file .build/corpus/fixture.wav --paced --blind --evict`. In one run each, opening the candidate took 7.45 ms for BS-RoFormer and 7.60 ms for HQ3. The first output arrived at 130 ms on the simulated 44.1 kHz clock. Both reproduced the expected Original, mute, restore and tail fade with zero wrong frames, underruns or extra foreground inference. Process CPU during this forced eviction run was 5.59% of one core for BS-RoFormer and 1.08% for HQ3. The BS-RoFormer run exceeded 5% during pressure handling. The tests include fixture input and output comparison work.

The ordinary BS-RoFormer repeat without forced eviction used 4.86% of one core. The candidate opened in 7.44 ms and the mixer started at 130 ms with no wrong frames, underruns or added inference. The margin below the 5% target is small and this single run does not establish sustained performance.

## Local imports and interrupted preparation

Generate the Xcode project from Prism/project.yml and add `PRISM_REPLAY=PRISM_REPLAY` to the xcodebuild invocation. In Settings → Cache enable Instant Replay, select Local audio and choose a DRM-free file you have permission to process. Use the temporary cache on builds without a provisioned device-only Keychain. Temporary entries cannot survive a relaunch. Choose the same file again to reopen it. A renamed byte-for-byte copy shares the entry. A re-encode gets a different digest.

Use a recording with matchable audio throughout the first six seconds and installed weights for the selected models. Set PRISM to the built Prism.app/Contents/MacOS/Prism executable.

```sh
Tests/ReplaySegments/run.sh
"$PRISM" --replay-local-test "$FILE" --hq3 --resume
"$PRISM" --replay-local-test "$FILE" --resume
```

The local test cancels after the first progress update, requires an empty catalog, opens a fresh store with the same ephemeral key and requires verified window reuse. It checks journal removal, then imports a renamed copy, checks entry identity and reads every stem block. Original must equal a fresh decode sample for sample. The test does not play through speakers. The reported reopen time ends before LocalTrack loads the original and starts output.

The encrypted journal retains progress for one import. It reserves at most one quarter of the cache limit for estimated window sizes and skips writes under low disk space. Clear Local Files removes the journal and completed local entries. Storage totals in Settings count completed songs only. Unverified segments never become standalone playable entries.

## Hardware-backed local beta

Run `scripts/replay-local.sh` with Xcode and XcodeGen installed. For a manual local-file build, use `PRODUCT_BUNDLE_IDENTIFIER=dev.lospi.Prism 'PRISM_REPLAY=PRISM_REPLAY PRISM_LOCAL_ENCLAVE'` with the ordinary app entitlements. The local beta skips upstream automatic updates. Keep the same signed app between launches. macOS may ask again for Keychain access when an ad hoc signature changes.

This build uses a dedicated cache under `~/Library/Caches/Prism/LocalEnclave-v1`. The non-syncing login Keychain item contains a public point and a [Secure Enclave encrypted key representation](https://developer.apple.com/documentation/cryptokit/storing-cryptokit-keys-in-the-keychain). A backup can include this opaque reference. The agreement key must be restored by the same Secure Enclave. The derived AES master key exists only in memory. A missing reference with an existing catalog fails closed. Clear All removes cached content even when a temporary session has hidden the persistent store. The Keychain reference is reusable. A device replacement requires preparing the recordings again.

The provisioned Data Protection Keychain build remains separate. The hardware-backed beta has a separate catalog. The default script supports local files only. Use `scripts/replay-local.sh --services` to include the experimental service integrations. Both require separate opt-in.

```sh
Tests/ReplayEnclave/run.sh
Tests/ReplayEnclave/app.sh "$PRISM" "$FILE" --hq3
Tests/ReplayEnclave/app.sh "$PRISM" "$FILE"
```

These checks create isolated, randomly named test Keychain items and remove them on exit. The app test runs the executable twice and requires the original entry ID and identical SHA-256 over all decoded output channels. On this Mac the six-second fixture reopened in 87 ms (Inst HQ3) and 429 ms (Studio). The 30-second fixture reopened in 103 ms (Inst HQ3). Timings cover prepare after vault open, excluding player startup and audio output.

## Muted physical playback after relaunch

Use the hardware-backed beta and a recording longer than three seconds. Run each command separately from builds or other load tests.

```sh
Tests/ReplayEnclave/app.sh "$PRISM" "$FILE" --hq3 --physical-output
Tests/ReplayEnclave/app.sh "$PRISM" "$FILE" --physical-output
Tests/ReplayDevice/run.sh
```

The first two commands compare decoded blocks across processes. On reopen the production local player sets its main mixer volume to zero before starting each hardware graph. The probe checks player clocks, gain setters, a seek while playing, explicit stop, restart and natural completion through a short final block. The first played block measurement includes a half second of scheduled playback. It is not first-sample latency. These checks leave the system volume alone and do not test subjective sound quality.

The third command exercises the live replay worker using a synthetic recording, a standalone mixer and a silent HAL callback. It measures timing, audio alignment before silencing, route invariance, same-recording splice recovery and foreign-track fallback.

## Independent model versions

Use the local beta with both models installed and an eligible local file at least three seconds long. These tests use temporary stores and disposable keys. The service quality upgrade requires a build with `--services` and Low Power Mode off.

```sh
Tests/ReplayCatalog/run.sh
"$PRISM" --replay-local-test "$FILE" --versions
"$PRISM" --replay-local-test "$FILE" --versions --hq3
"$PRISM" --replay-test --service-fixture --upgrade
```

The local checks create and reopen both versions from the same file, compare their IDs and pin states, then clear one model and verify the other survives. The catalog checks include opening older manifests containing unfinished jobs. In Settings → Cache, check the unique song count, version count, model filters and storage totals. Switching models should leave the existing cache intact without a prompt.

## Service interval verification

Run the following with the executable built by `scripts/replay-local.sh --services`.

```sh
Tests/ReplayServices/run.sh
"$PRISM" --replay-test --service-fixture
"$PRISM" --replay-test --service-fixture --hq3
```

These use generated audio, isolated directories and disposable keys. The standalone test supplies a prior track tail, exercises inactive refusal, reopening, revocation, foreign audio and clear. The app tests use real model weights and compare every output stem to the original inference. No account playback or protected recording is used.

Enable Instant Replay, then opt into each permitted source separately in Settings → Cache. Select that app as the input and use a streaming separation model. Only emitted intervals of at least three seconds are eligible. Pausing, changing tracks, flushing or stopping can finalize an interval. Notifications do not guarantee sample boundaries. Crossfades, delayed notifications, missing IDs and pending live output may reduce coverage or cause a live fallback. Rebuild Cache starts a replacement. An expired entry is ineligible even if pinned. Files are removed at catalog open or maintenance. Expiration cannot erase files while the Mac is off.

## Desktop player model switching

Use a paused, eligible track at least 30 seconds long. The runner takes control of the selected desktop player during each test. Close other Prism sessions before testing.

```sh
scripts/replay-local.sh --services --player-probe
Tests/ReplayPlayers/run.py music --versions --opening
Tests/ReplayPlayers/run.py music --versions --reverse
```

The first command after the build captures Inst HQ3, reopens it, pins it, captures BS-RoFormer Responsive, reopens that version and switches back to Inst HQ3. The second reverses model order. Each pass uses a fresh process with the same temporary vault. The runner plays 13 seconds for a capture and 8 for a hit. Use `--opening` to start at zero regardless of the saved playback position. The runner checks the seek position and requires at least four seconds of player clock progress per pass. Every hit requires at least 80 cached polls on the selected model’s exact entry ID, unchanged catalog IDs, no fallback and no additional foreground separation. Check the transport counters and underruns separately, since these do not determine the exit code. The probe verifies the pin stays with the original version. It restores the paused position and deletes its test vault and key. By default the probe mutes output. Use the separate audible procedure below to check the transition.

## Synchronization regression checks

Run `Tests/ReplayStartup/run.sh` for stereo device padding and conversion phase and `Tests/ReplayServices/run.sh` for streaming recovery, independent versions and model-specific clearing. The worker discards only leading frames with exact digital silence on both channels before converting a new service stream. Verification can retry a short failure using more unplayed input. The matcher can correct a small fractional delay at a known position and reruns the acceptance checks.

In the synthetic alternate-take comparison, the original and revised matchers both accepted 8 of 798 short 60 ms windows at a supplied position. Both rejected all 168 alternate-take windows of 24 hops. These measurements concern verification at a known position, separate from initial recording identification.

### Live Apple Music results · 19 December 2026

Five isolated runs used subscription tracks and a muted 96 kHz tap. Two runs from song openings completed all five passes, one in each model order on different songs. All six hits used the selected entry ID with zero foreground separator GPU time. Both runs retained two independent versions and the original pin, with no underruns or transport errors.

Three runs fell back to live processing on the first reopen before a model switch. Both 28-second seeks failed, one starting with each model. A BS-RoFormer opening also failed on the song whose Inst HQ3 opening passed. These results verify persistence across launches when matching succeeds. They leave initial acoustic synchronization unreliable and do not establish seamless in-place switching.

### Acquisition and early seeks · 19 December 2026

The resident separator hashes its model before the tap starts. Candidate scans distribute their word budget across the query. A fractional adjustment after a low-confidence global search must win a second global search at the same frame with at least 0.99 confidence. The normal identity checks still apply.

After a failed initial search, the service pipeline can use a unique 120 ms suffix to propose an offset every 40 ms. It verifies the overlap and separately checks its onset. If the first 60 ms has too little signal, the onset check can expand from the same frame. An identity rejection ends that attempt. Up to 100 ms before the stored interval plays as silence on the stem channels while Original preserves the live stereo input. Longer unmatched input falls back to live separation. Run `Tests/ReplayServices/run.sh` for the exact boundary, mixed onsets, quiet intros and callback batching.

Two isolated Apple Music runs at 28 seconds completed all five passes in opposite model orders. The first BS-RoFormer capture logged one overload and two timestamp discontinuities. An opening run then exposed a quiet onset rejection. With the onset extension, a subsequent opening run completed all five passes with one underrun during live capture. All nine cache hits in those successful runs used the expected version, zero extra foreground GPU seconds and zero underruns. The player was active, so these checks used the current subscription selection, without assuming it matched earlier library fixtures. Output was muted and each pass used a new process.

A final forward-order 28-second run with the onset extension also passed. BS-RoFormer verified an offset of −12 frames from 6,324 input frames (143 ms of input at 44.1 kHz). The original channel preserved all 12 early frames. Live BS-RoFormer capture reported one underrun. All three hits reported zero underruns and no extra foreground separation.

### Live startup reserve and audible model changes · 19 December 2026

When the measured cost of live separation exceeds half a step, the mixer can wait up to one additional step for a second block. The wait ends early once the reserve fills or the input goes quiet. Immediate cache hits bypass this reserve. The probe warms the model with the same shape as normal playback before testing live processing.

Run `Tests/ReplayTransitions/run.sh` to check the production 30 ms blend at three offsets in both directions. The test verifies stereo reconstruction, the vocal and backing envelopes, exact Original playback and rejection of unrelated audio. It does not start a device.

For physical output, use a paused eligible track and the probe build. These commands **play sound** at 18% linear stem gain. System and player volume settings stay unchanged. Music can play directly while the tap is detached.

```sh
scripts/replay-local.sh --services --player-probe
Tests/ReplayPlayers/run.py music --versions --audible
Tests/ReplayPlayers/run.py music --versions --audible --reverse
```

The sixth pass preloads both models, starts one cached engine and switches to the other on the same process tap after 40 cached polls. The source keeps playing. Each engine must use its expected cached ID without extra separation or underruns. The runner also requires a verified crossfade and flags more than 30 ms between the last and first output callbacks above 0.0001 full scale. Silence in a recording can affect this metric. It measures Prism output, not room sound or the duration of any direct playback. Loading a cold model from the UI can add further delay.

On the 96 kHz Apple Music route, four live captures and six separate-process cache hits produced nonzero output with zero underruns, late callbacks or overloads. The second BS-RoFormer chunk arrived with 1.000 and 1.002 seconds buffered. Both in-process switches applied the 1,323-frame blend, but **failed continuity**. The gap was 2,120 ms from Inst HQ3 to BS-RoFormer and 804 ms in reverse. These measurements prompted the separate gap check. The engine stops its tap before the next engine can acquire the recording, so a successful blend alone cannot ensure uninterrupted output.
