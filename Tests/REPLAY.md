# Smart Cache verification

The [Smart Cache design](../SMART_CACHE.md) defines the acceptance matrix. Smart Cache starts off, and each source requires separate opt-in. Test fixtures supply boundaries and audio continuity. Service playback needs corresponding evidence before it can publish a version. Dated results in this guide were collected with earlier betas and serve as comparison points.

## Standalone checks

Run from the repository root on macOS with Xcode selected.

```sh
Tests/LiveBufferProfiles/run.sh
Tests/LiveBufferPolicy/run.sh
Tests/ReplayCatalog/run.sh
Tests/ReplayControl/run.sh
Tests/ReplayVault/run.sh
Tests/ReplayVault/run.sh --bench
Tests/ReplayIntegration/run.sh
Tests/ReplayMatcher/run.sh
Tests/ReplayKeychain/run.sh
```

The catalog suite uses isolated fixtures to verify one-time migration, failure recovery, one saved version per model, expiry, pinning, storage limits, rebuilds and exclusion reversal. Integration uses the production encrypted vault, catalog, writer, matcher and reader with temporary storage and ephemeral keys. The control suite checks persisted source permissions, playback actions and status counters. The matcher generates deterministic synthetic signals. Its exit code checks for wrong matches. Read rejection and ambiguity counts separately. The matcher reports computation time after receiving a query, which excludes the time required to collect audio.

Keep the baseline app and a matching catalog copy for rollback. Run migration checks with temporary fixtures or isolated copies. A migrated format 2 catalog requires the Smart Cache build. Use the original catalog copy with the baseline app.

## Model and mixer checks

Regenerate the project with XcodeGen from Prism/project.yml and add `PRISM_REPLAY=PRISM_REPLAY` to the Release xcodebuild invocation. Use the executable inside the built app with the relevant weights installed.

```sh
Prism --replay-test --paced
Prism --replay-test --hq3 --paced
Prism --replay-test --paced --blind --evict
Prism --replay-test --paced --continuous
Prism --replay-test --blocked-skip
Prism --replay-test --hq3 --blocked-skip
Prism --replay-test --file "/path/to/authorized.wav"
```

The default six-second fixture uses a chirp and noise. The first pass runs separation and writes encrypted chunks. The second checks stem hashes and the incoming Original channels. The paced probe drives the mixer through a simulated 44.1 kHz device with 441-frame callbacks. It checks mute and restore, compares samples outside fades and measures process CPU and additional foreground inference. Continuous Playback includes the model's buffering target.

The blocked-skip probe holds an old inference open while the engine jumps to the saved fixture. It requires audible verified output within 750 ms, releases the old inference, then checks the solo stem sample by sample across completion. It uses an isolated store and simulated output without controlling a music player.

## Historical local observations · 17 December 2026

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

## Device acceptance matrix

- Test at least 20 natural Apple Music transitions per validation set in a signed app. Include repeats, skips, pauses, model switches, source revocation and transition settings in both timing modes. Include Spotify desktop when available.
- Count eligible cache starts before observing the match result. Record first rendered output, verification time and interruption duration independently. Compare cached inference, CPU, GPU, memory and capture overhead on matched routes and recordings.
- Check both mixers against rendered audio while saving, using a version and returning to live processing. Verify individual source opt-ins, queued rebuilds, exclusion restoration and VoiceOver.

## Deletion and signing

Confirmed Clear All removes the dedicated replay directory, including inaccessible files, without opening the Keychain. The integration tests simulate a wrong key, delete twice and reopen an empty store. Automatic recovery leaves unreadable storage intact. Source-specific deletion requires a readable manifest.

The default Keychain harness tests refusal when a signed probe lacks authorization. A refusal does not verify persistence. For a positive test, supply a matching local macOS provisioning profile with `Tests/ReplayKeychain/run.sh --profile /path/to/App.provisionprofile`. The test uses isolated service and account names. A signed replay build must also select `CODE_SIGN_ENTITLEMENTS=Resources/PrismReplay.entitlements` and a profile authorizing that app's access group. Ordinary builds keep their existing entitlements.

Run `Tests/ReplayKeychain/run.sh --auto-profile` for the local beta identity or add `--bundle-id com.mattfalconer.Prism` for the upstream identity. Automatic selection requires a matching app ID or covering macOS wildcard and exits before signing if neither is usable.

In the historical signing check, `Tests/ReplayKeychain/run.sh --diagnose-local` exercised ad hoc, Apple Development and Developer ID signing. With the ordinary entitlements, the vault returned `errSecMissingEntitlement` (−34018) without creating a directory or a fallback key. With a restricted access group and no matching profile, macOS terminated the probes at launch. None of the nine local macOS profiles matched Prism. Two explicitly isolated probes signed under other installed app identities verified device-only Keychain persistence, concurrent initialization and cleanup. The Prism-specific provisioned test remained open.

## Real recordings and historical corpus results · 18 December 2026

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

## Physical output and historical recovery results · 18 December 2026

Run `Tests/ReplayDevice/run.sh` with the default output active. This standalone test drives CoreAudio output callbacks with a synthetic eight-second fixture. It uses the production replay pipeline, ring and resamplers, a test mixer mirroring LiveEngine, and no inference. All hardware buffers stay silent. The test leaves the default output, sample rate and buffer size unchanged.

The built-in MacBook Pro output ran at 96 kHz with 512-frame buffers. The device reported another 17.48 ms of output latency. The last run passed 69 checks with one finding. Known startup took 106.7 ms, blind entry at 4.5 s took 128 ms and Continuous Playback took 2,074.7 ms. During ordinary replay the process used 1.64% of one core. RSS grew 93.8 MB including locked rings and test buffers. This is a single-device sample.

In that run, ordinary playback, hold/resume and a clean mid-track entry recorded zero underruns. The harness routes samples through a test mixer without a live separator, so it cannot time the return of audible live separation.

The full synthetic matcher run passed with zero hard failures. It rejected all 700 limiter challenges. One-second resampled queries improved from 46 to 87 correct out of 100, with 11 ambiguous and two rejected. At 120 ms, 88 resampled queries matched, seven were ambiguous and five were rejected. Two stale hints still selected different occurrences of identical audio. The 30-minute reference used 16.12 MiB. A 120 ms global search took 7.25 ms at P95 after collection and returned 28 correct positions in 40 trials, with nine ambiguous. The 30-second real clip result does not generalize to every long recording.

### Paced model playback with a real excerpt

Both models also ran the FMA 114556 fixture through the production mixer with `--file .build/corpus/fixture.wav --paced --blind --evict`. In one run each, opening the candidate took 7.45 ms for BS-RoFormer and 7.60 ms for HQ3. The first output arrived at 130 ms on the simulated 44.1 kHz clock. Both reproduced the expected Original, mute, restore and tail fade with zero wrong frames, underruns or extra foreground inference. Process CPU during this forced eviction run was 5.59% of one core for BS-RoFormer and 1.08% for HQ3. The BS-RoFormer run exceeded 5% during pressure handling. The tests include fixture input and output comparison work.

The ordinary BS-RoFormer repeat without forced eviction used 4.86% of one core. The candidate opened in 7.44 ms and the mixer started at 130 ms with no wrong frames, underruns or added inference. The margin below the 5% target is small and this single run does not establish sustained performance.

## Local imports and cancellation

Generate the Xcode project from Prism/project.yml and add `PRISM_REPLAY=PRISM_REPLAY` to the xcodebuild invocation. Enable Smart Cache and use **Local audio → Choose Audio File…** to select a DRM-free file you have permission to process. Use the temporary cache on builds without a provisioned device-only Keychain. Temporary entries last only for the process. Choose the same file again to reopen it. A renamed byte-for-byte copy shares the entry. A re-encode gets a different digest.

Use a recording with matchable audio throughout the first six seconds and installed weights for the selected models. Set PRISM to the built Prism.app/Contents/MacOS/Prism executable.

```sh
"$PRISM" --replay-local-test "$FILE" --hq3 --cancel
"$PRISM" --replay-local-test "$FILE" --cancel
```

The local test cancels after the first progress update and requires an empty catalog. After a complete preparation it imports a renamed copy, checks entry identity and reads every stem block. Original must equal a fresh decode sample for sample. The reported reopen time ends before LocalTrack loads the original and starts output.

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

Use the local beta with both models installed and an eligible local file at least three seconds long. These tests use temporary stores and disposable keys.

```sh
Tests/ReplayCatalog/run.sh
"$PRISM" --replay-local-test "$FILE" --versions
"$PRISM" --replay-local-test "$FILE" --versions --hq3
```

The local checks create and reopen both versions from the same file, compare their IDs and pin states, then clear one model and verify the other survives. In Smart Cache settings, check the unique song count, version count, model filters and storage totals. Switching models should leave other models' versions intact. Change the latency preset and verify that the existing compatible version remains eligible. Queue **Rebuild on Next Play** to test a replacement at the selected preset.

## Complete service recording verification

Run the following with the executable built by `scripts/replay-local.sh --services`.

```sh
Tests/ReplayServices/run.sh
"$PRISM" --replay-test --service-fixture
"$PRISM" --replay-test --service-fixture --hq3
```

These use generated audio, isolated directories and disposable keys. The standalone test supplies a prior track tail, exercises inactive refusal, reopening, revocation, foreign audio and clear. The app tests use real model weights and compare every output stem to the original inference. No account playback or protected recording is used.

Enable Smart Cache and opt into a permitted source in Smart Cache settings. Use a streaming separation model and allow Automation to check the player position. Skip a song after several seconds, start one midway and seek during another. Each incomplete listen should leave the saved versions unchanged. A continuous listen from the opening through a natural end can save after the entire separator output drains. Check Saved Songs and replay from the middle with the same model. Pausing and resuming at the same position can preserve a pass.

Use **Use Live Processing for This Listen** to bypass a version for one listen. Queue **Rebuild on Next Play**, interrupt the next listen, then verify the previous version and rebuild request are still present. Let a later eligible listen finish and verify the replacement, pin and cleared rebuild request. Exclude a song with more than one saved model, confirm every version disappears, then lift the exclusion using **Allow Caching**.

## Desktop player model switching

Use a paused final track at least 30 seconds long with nothing queued after it. Turn off repeat, shuffle and autoplay. Close other Prism sessions before testing. The probe controls the desktop player. If the player clears its selection or no longer permits restoring the paused position at the end, the runner reports failure and leaves the queue alone.

```sh
scripts/replay-local.sh --services --player-probe
Tests/ReplayPlayers/run.py music --last-track --versions --opening
Tests/ReplayPlayers/run.py music --last-track --versions --reverse
```

First the runner confirms an early pause and shutdown leave no entry. Each model then plays the whole song once for capture. Replay starts midway by default or at zero with `--opening`. Fresh processes share an isolated vault and check the selected version, stable IDs, original pin, no fallback and no additional foreground inference. The probe mutes its own output unless `--audible` is selected. Review transport counters separately.

## Synchronization regression checks

Run `Tests/ReplayStartup/run.sh` for stereo device padding and conversion phase and `Tests/ReplayServices/run.sh` for bounded selection and recovery, independent versions and model-specific clearing. Each acquisition attempt uses at most 500 ms of incoming audio. If no compatible version exists, the worker starts live processing immediately and stages a save only for an eligible pass. A failed verification sends pending input to live separation. Only an Apple Music jump permits a second attempt followed by up to four 500 ms checks during live processing. A late match requires another 120 ms of verified continuation before cached playback. After a final failure the worker stays live for that selection. Cached playback verifies the audio every five seconds and responds immediately to known transport and authorization changes. A discrepancy can trigger one bounded position check on the current version.

In the historical synthetic alternate-take comparison, the original and revised matchers both accepted 8 of 798 short 60 ms windows at a supplied position. Both rejected all 168 alternate-take windows of 24 hops. The comparison used known positions.

### Historical Apple Music results · 19 December 2026

Five isolated runs used subscription tracks and a muted 96 kHz tap. Two runs from song openings completed all five passes, one in each model order on different songs. All six hits used the selected entry ID with zero foreground separator GPU time. Both runs retained two independent versions and the original pin, with no underruns or transport errors.

Three runs fell back to live processing on the first reopen before a model switch. Both 28-second seeks failed, one starting with each model. A BS-RoFormer opening also failed on the song whose Inst HQ3 opening passed. These results verify persistence across launches when matching succeeds. They leave initial acoustic synchronization unreliable and do not establish seamless in-place switching.

### Historical acquisition and early seeks · 19 December 2026

Two isolated Apple Music runs at 28 seconds completed all five passes in opposite model orders. The first BS-RoFormer capture logged one overload and two timestamp discontinuities. An opening run then exposed a quiet onset rejection. With the onset extension, a subsequent opening run completed all five passes with one underrun during live capture. All nine cache hits in those successful runs used the expected version, zero extra foreground GPU seconds and zero underruns. The player was active, so these checks used the current subscription selection, without assuming it matched earlier library fixtures. Output was muted and each pass used a new process.

A final forward-order 28-second run with the onset extension also passed. BS-RoFormer verified an offset of −12 frames from 6,324 input frames (143 ms of input at 44.1 kHz). The original channel preserved all 12 early frames. Live BS-RoFormer capture reported one underrun. All three hits reported zero underruns and no extra foreground separation.

### Audible model changes and historical results · 19 December 2026

When the measured cost of live separation exceeds half a step, the mixer can wait up to one additional step for a second block. The wait ends early once the reserve fills or the input goes quiet. Immediate cache hits bypass this reserve. The probe warms the model with the same shape as normal playback before testing live processing.

Run `Tests/ReplayTransitions/run.sh` to check selected-model versions and service routing during simulated player transitions. Run the following probe to measure a physical model handoff.

For physical output, use a paused eligible track and the probe build. These commands **play sound** at 18% linear stem gain. System and player volume settings stay unchanged. Music can play directly while the tap is detached.

```sh
scripts/replay-local.sh --services --player-probe
Tests/ReplayPlayers/run.py music --last-track --versions --audible
Tests/ReplayPlayers/run.py music --last-track --versions --audible --reverse
```

Passes six and seven preload both models and exercise opposite directions on the same pair of cached entries. Each pass starts one cached engine and switches to the other on the same running process tap after 40 cached polls. The source keeps playing. Each engine must use its expected cached ID without extra separation or underruns. The runner also requires a verified crossfade and flags more than 30 ms between any consecutive callbacks above 0.0001 full scale. Silence in a recording can affect this metric. It measures Prism output, not room sound or the duration of any direct playback. The probe does not measure cold model loading from the UI.

Before the handoff change on the 96 kHz Apple Music route, four live captures and six separate-process cache hits produced nonzero output with zero underruns, late callbacks or overloads. The second BS-RoFormer chunk arrived with 1.000 and 1.002 seconds buffered. Both in-process switches applied the 1,323-frame blend, but **failed continuity**. The gap was 2,120 ms from Inst HQ3 to BS-RoFormer and 804 ms in reverse. These measurements prompted the separate gap check. The old engine stopped its tap before the next engine could acquire the recording.

### Shared-tap handoff

For cached service playback, Prism prepares the installed destination model while the current mix continues. The engines receive the same tap input during acquisition. For immediate replay, the mixer aligns read positions using the input and output frame counters, then blends the stereo mixes over 30 ms. A successful switch requires the incoming model’s own entry, no extra inference, a completed blend and continuous output. Capture, verification and model switching use the same temporary store until the runner cleans up.

The two directions share a single test command. Use `--reverse` to reverse the capture order. The 30 ms threshold includes ordinary device callback spacing. A passing result cannot establish subjective sound quality, and output intervals measured on different devices or at different rates are not directly comparable.

To isolate cached switching, run `Tests/ReplayPlayers/run.py music --last-track --versions --audible --switch-only`. This runs two silent preparation passes followed by two audible handoffs. The preparation counters remain visible. Only the audible switches count toward the continuity result in this mode. Use the full command above to require zero underruns during live separation as well.

On 19 December 2026, the 48 kHz Apple Music switch-only run measured maximum audible callback intervals of 12.545 ms from Inst HQ3 to BS-RoFormer and 11.000 ms in reverse. Both switches finished the blend with the expected cache IDs, zero extra inference, zero underruns, zero late callbacks and zero overloads. The runner restored the paused track and position. The broader test remains open because BS-RoFormer reported one underrun during live capture before switching. The 96 kHz route and cold UI model selection still need repeat validation.

### Adaptive live buffering

The worker measures successful live separation, skipping warm-up, cached renders and interrupted work. Production profiles use the model ID and exact context, step, lookahead and crossfade. Within each plan the power buckets are normal, battery and constrained (Low Power Mode or serious/critical thermal pressure). The startup estimate uses the 90th percentile of up to 24 recent timings. A moving average follows current inference cost and the influence of old samples decays. The worker publishes a target delay in output-device frames. During priming, time already spent collecting input and separating it counts toward the target.

The callback starts immediate replay as soon as verified audio arrives. Continuous Playback on a service sizes the buffer for live lookahead, inference cost and a safety margin using warm-up timing and history. It retains model weights while playing cached audio and releases scratch space on memory pressure. Local Continuous Playback keeps the nominal preset delay. The native path retains its 128 ms cap. Once playing, Prism can adjust the amount of audio per inference within the model's context limit. It only waits for additional reserve at startup or when refilling an empty buffer. Sustained processing slower than the maximum supported step can still cause underruns.

Run `Tests/LiveBufferProfiles/run.sh` to check isolated persistence, expiration, invalid data, concurrent access and separation of power and model histories. Run `Tests/LiveBufferPolicy/run.sh` for simulated callbacks at 44.1, 48 and 96 kHz. The Responsive traces use measured emitted durations and processing times. Balanced, Studio and HQ3 include synthetic timing variations. For physical checks use a local file long enough for several inference windows. The command-line probes do not train normal app preferences.

```sh
for mode in responsive balanced studio; do
  "$PRISM" --live-test "$AUDIO" --offset 0 --seconds 19 --preset original --mode "$mode" --out "$TMPDIR/$mode"
done
"$PRISM" --live-test "$AUDIO" --offset 0 --seconds 19 --preset original --model inst-hq3 --out "$TMPDIR/inst-hq3"
"$PRISM" --replay-test --hq3 --paced
"$PRISM" --replay-test --hq3 --paced --continuous
```

Check the reported underruns, output alignment and compared duration in addition to the exit code. The Original preset exercises the full inference path while providing the source as a timing reference.

On 19 December 2026, a 19-second local fixture ran through the physical 48 kHz route with the speaker mix silenced. The final run reported zero underruns for all four plans. Maximum reported engine delays were 5.23 s (Responsive), 5.67 s (Balanced), 8.75 s (Studio) and 0.68 s (Inst HQ3). Earlier tuning runs had one underrun each in Balanced and Studio, and one silent Responsive recording failed alignment. The alignment check now rejects missing peaks safely. Processing costs varied between passes, so these numbers are observations from a single route. They do not establish performance during longer listening, all thermal conditions or Apple Music playback.

The 44.1 kHz paced HQ3 fixture started at frame 4,410 (100 ms) in immediate mode and 29,547 (670 ms) in Continuous Playback. Both runs reported zero underruns, zero wrong frames after the fade and no additional inference.

### Apple Music song transitions

* Run `Tests/MusicTransitions/run.sh` to simulate Music transport notifications, including a short pause near the end, an intentional pause, a skip, an end and switching away. The test injects preferences to check mode names, duration, missing values, master-switch precedence, timed and explicit refresh, source changes and the pause checks without changing Music.
* Run `Tests/ReplayTransitions/run.sh` for 30 synthetic segues. The encrypted fixtures exercise early, mid-fade and late announcements, 0–12 s linear or equal-power fades, and different callback sizes. Every input frame must appear once in order through Live routing when Crossfade or AutoMix is enabled.
* For the physical test, note the selected transition style and duration, player source, model, output route and baseline counters. Observe 20 natural track changes without skipping. Count Music overlap events separately from track changes. Confirm both mixers remain Live with transitions on, retained versions are unchanged, and usual selection resumes at the next eligible start after transitions are disabled. Confirm the playhead advances beyond the output delay and compare Prism input, output, underruns and overloads. Record user commands separately. If playback stops, preserve the event order and compare with Music alone when the same queue is available.

### Late Apple Music announcements

Run `Tests/ReplayServices/run.sh` to exercise an 820 ms late notification, including a stereo opening across the ring wrap, missing history and a continuous signal without a clear boundary. The Apple Music worker reserves two seconds behind the input cursor. For a late announcement of up to two seconds it looks for a unique onset after at least 15 ms of digital silence on both channels, within 120 ms of the sampled playhead estimate. The worker refuses recovery across an input gap or after the separator has emitted the opening. A skip can reuse unplayed input after a flush. A natural transition adjusts capture accounting while playback continues in order.

For a manual check, enable Apple Music caching, turn song transitions on and then off during playback, and let a new song start. Check both a normal transition and a manual skip. Listen for a repeated opening. Only a complete uninterrupted listen should create a saved version. Inspect the local decisions with

```sh
/usr/bin/log show --last 15m --style compact --predicate 'subsystem == "com.mattfalconer.Prism" AND category == "capture"'
```

A late notification without a distinct onset should stay live. A recovered opening must still pass the clock, continuity, duration and output checks before commit.

### Apple Music announces playback before audio starts

With transitions disabled, a skip can announce a new song while the playhead is still at zero. Prism allows up to three seconds for Music to start. A moving sample can arrive up to 750 ms after the deadline if its position shows playback began in time. A zero reading after the deadline rejects the capture. This validation runs independently of audio rendering. The existing 150 ms drift tolerance, sample freshness checks and complete-song requirements still apply.

Run `Tests/ReplayServices/run.sh` for the observed 1.107 s frozen reading, movement at 1.14 s, exact deadline and over-limit cases. During a live test, inspect the capture log above for the startup delay or rejection, then allow the song to finish and check for a commit. A successful clock check alone does not establish that every audio frame was captured.

### Service capture peaks

Run `Tests/ReplayPeaks/run.sh` to compare sample peaks before and after the production 48 kHz to 44.1 kHz conversion. Run `Tests/ReplayServices/run.sh` to verify cache acceptance, rejection, cleanup and lossless readback.

The service worker checks both device channels at the input rate, including when no conversion is needed. This beta accepts varying peaks above full scale. It rejects a nearly flat plateau at or above full scale on either channel lasting at least 0.25 ms, rounded up to a whole frame (12 frames at 44.1 or 48 kHz and 24 at 96 kHz). Runs span worker blocks and reset on engine flush or input discontinuity. A single sample at or above √2 in magnitude, nonfinite audio or malformed stereo still fails. This is a conservative heuristic for sustained clipping. It cannot prove whether a recording contains audible distortion.

Checked service audio retains the same √2 limit after conversion. Local and unchecked captures still use the strict full-scale limit. No gain adjustment or limiting is applied. The capture log reports the first full-scale event and any rejection with the device block peak, longest flat plateau in frames and rate. `clippedInput` indicates a rejected input peak or run. `excessiveResampledPeak` indicates a converted sample reached the headroom limit. Storage outcomes include `lowDisk`, `cacheLimit`, `vaultUnavailable`, `diskWriteFailed` and `commitFailed`.

The Performance panel displays capture, model and output device rates while the engine is active. Run `Tests/ReplayRateBench/run.sh` for the synthetic conversion benchmark. Neither path changes the system output rate.

### Asynchronous Music opening validation

The early announcement regression uses a zero reading followed by two
moving positions. The recorded 96 kHz cursor places the estimated start
105,200 device frames into the queued input. The cache must exclude that
prefix even when no silence separates the songs. `Tests/ReplayServices/run.sh`
checks both worker paths with a synthetic preceding song, exact encrypted
readback, and rejection when one input or output frame is missing.

The audio worker no longer waits up to 100 ms for AppleScript. When live separation starts before the playhead is available, the mixer continues normally. Prism holds the cache writer's opening audio in memory, bounded to six seconds at model rate including up to two seconds of preceding lookahead. Verification can credit an earlier onset only if the corresponding audio is retained. Already discarded samples cannot be recovered from a timestamp. Input loss, cancellation, missing proof, or exceeding the buffer limit prevents a partial save.

Run `Tests/ReplayServices/run.sh` to exercise a first playhead reading at 461 ms with and without 250 ms of already queued audio. The test checks live sample delivery, no staged audio files before proof, cancellation, and exact encrypted readback after a complete listen. The capture log records the verified offset in model frames or the reason the opening was rejected.

## Diagnostic beta for complete-song capture and live performance

Run `Tests/MusicTransitions/run.sh` for early and delayed announcements and mismatched
track IDs. Three regression cases use measured opening and terminal times
with synthetic uninterrupted playhead updates in between. Run
`Tests/ReplayServices/run.sh` for retained openings, delayed tails, rejection
of incomplete input, and encrypted readback.

For a confirmed Apple Music clock, a position held at the reported duration
can wait for a terminal notification up to two seconds after the predicted
end. The same allowance applies to a verified successor clock. Without either
piece of evidence the confirmed clock retains its 1.5-second limit. In the capture log, “Music playhead at duration, waiting for terminal
event” means the capture is still pending. Check for the subsequent terminal
event, full output count and successful save. Repeated frozen readings
cannot refresh the last moving sample or extend the deadline.

`Tests/PerfLogRecovery/run.sh` exercises the production writer in temporary
storage. When a log or its directory disappears, the next successful write
restores the session header and resumes recording. If another file occupies
the path, the writer selects a new name. Deleted samples and records missed
during a storage outage are unavailable.

Build separately with `scripts/replay-local.sh --services --audit`. The result
is `.build/audit-beta/Prism.app`. Only run one beta at a time. This build
shares settings and storage with the local beta. The flag adds diagnostics
without changing replay eligibility or the delivery policy.

During normal listening, keep the model and output route fixed. Collect
at least 30 uninterrupted, non-overlapping song transitions. Keep pauses,
seeks, and manual skips as separate negative controls. Preserve the time
range and process ID. Use the following filter for the pass timeline.

```sh
/usr/bin/log show --last 3h --style compact --predicate 'process == "Prism" AND (eventMessage CONTAINS "pass=" OR category == "audit")'
```

Join query, observation, end and seal events on process and pass
(announcement uptime). Query times bracket script execution. Only observations
were delivered to the pass. Compare end residual in seconds with the
independent observed minus expected frame count at 44,100 Hz. A seal
attempt can still have pending output. Confirm final commit separately.
A predicted clock alone cannot establish exact audio boundaries. Report
eligible complete captures and any partial or wrong captures separately.

The performance JSONL system samples include an optional `audit` object.
Compare cumulative `dropped` (input) and `outputDropped` (output) within one
engine lifetime. These count rejected device frames. Queue occupancy is
approximately `written - consumed` on input and `outputQueued` on output.
Individual counters can advance between reads. The last valid tap sample
and host tick pair may be absent or stale. Compare host with hostNow in
Mach ticks. No new audio, track identifiers or titles are logged.
Keep logs local. See ReplayPerformanceAudit for offline reproduction.

### Skips immediately after a natural ending

Run `Tests/ReplaySkip/run.sh` to exercise the worker's skip and retirement
logic with a deterministic separator. Check both an already retiring song
and one with unread input at the skip boundary. Only pre-skip frames may
complete the capture. The saved stems must match the complete fixture.
Missing frames, invalid input and interrupted playback must leave no entry.
On a device, skip the next song within its first second. Check for a commit
of the completed song and verify that no old tail returns to the speakers.

The same harness checks opening recovery at 96 kHz. A cached listen and
a failed match that returns intact audio to Live must both keep their pass.
A writer still needs proof of the opening after trimming startup silence.
An unavailable opening with no owner must still fail.

The split-read test sends 377 frames of the next window in the same read as
the failed opening. It checks the separator output and Original channels
sample for sample across the live-to-cached handoff. For a manual check,
restart the current song and then skip back to a saved one. Check the audit
log for the full query, suffix, padding and onset outcomes on a miss. Check that an early miss still sends audio to the live separator. After two
misses, look for up to four live probe results. A successful late probe
must confirm the next block before reporting Cached. A seventh window must
never restart the search. The final-window separator test includes live
frames already emitted and checks both the remaining tail and Original.

In an audit build, compare the replay selection, lookup and status messages
with the worker's opening decision. Closing a pass without a writer does
not indicate that Prism cancelled a recording. Run `Prism --perf-report`
with the session JSONL path to inspect slow chunks and restarts. New audit
logs include roughly one-second GPU windows during priming. Older logs use
roughly five-second windows. Overlapping app activity alone cannot establish
what caused a slowdown.

### EQ changes

In diagnostic builds, filter the audit log for `sync probe`. Compare the
same queue item in both directions. `hint` and `frame` are model-rate
sample positions (−1 means unavailable). `raw` is the initial correlation,
`score` the last measured correlation. `phaseTried` and `phaseUsed` are
fractional sample offsets. A rejected correction may still have measurements
for its last trial even though the decision retains the initial rejection.
`worstDB` is the absolute peak band deviation after gain normalization.
The three signed band differences are live minus saved. Compare full windows
separately from onset checks. A weak correlation can put the measurement
at the wrong position, so it cannot establish a change of EQ by itself.

Run `Tests/ReplayBandAudit/run.sh` to check that the ordinary and audit builds
agree on gain changes and reject EQ boosts and cuts. Audit builds report up
to three affected frequency bands with signed differences in dB. A spectral
difference alone cannot identify the player's EQ setting.

For a live check, cache a complete Apple Music song with Rock EQ enabled.
Repeat the same opening with Rock on, off, then on again. Check the Music
effects logs alongside Prism's acoustic verification events. Restore the
original EQ and playback position. On the 96 kHz route on 2026-12-20, the
pre-change beta locked on both Rock passes and rejected the middle pass
with a 4.31 dB spectral mismatch.

`Tests/ReplayServices/run.sh` covers immediate Live fallback for a significant EQ mismatch during cached playback, preservation of the saved version and a fresh selection after a seek.

### Fractional timing and live recovery

Run `Tests/ReplayRoute/run.sh` with the prepared corpus to test the opening
and subsequent verification windows on different sample grids. The prior
timing estimate may help verify a prefix or the next contiguous window.
A corrected match must still pass the ordinary rejection checks and reach
0.99 confidence at the exact expected frame. Include one-frame seeks,
spliced audio and filtered audio as negative controls.

Run `Tests/ReplayServices/run.sh --audit` to exercise the same selection cases with diagnostics enabled. In the Performance panel, compare verification attempts, sync failures and live fallbacks separately. Use the rendered output to check that recovery preserves frame order and the listener's mix.

Run `Tests/LiveBufferPolicy/run.sh` for the Studio transition simulation.
For live validation with Continuous Playback off, let a cached song end
naturally before an uncached one. Record latency just before the switch,
time to first live block, and the change in interrupted seconds. Compare
gaps with equal starting latency. A smaller cache delay leaves less queued
audio to cover live model startup.
