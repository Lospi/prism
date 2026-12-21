# Prism Instant Replay

> **Historical design and private beta behavior.** See the [Smart Cache specification and implementation plan](SMART_CACHE.md) for the approved redesign. Its decisions take precedence where the two documents differ. The distribution gates remain in effect.

**18 December 2026 amendment** — [ADR 0006](docs/adr/0006-local-recordings-and-segments.md) adds user-selected DRM-free local files to Q1 and separate progressive segment validation to Q3. Complete entries still require full coverage. Q52 still applies independently to each subscription service.

**Private service beta amendment · 19 December 2026**

The opt-in Apple Music and Spotify beta now publishes only complete songs. A short cache hit could end in the middle of a song, forcing the live separator to buffer new input while the listener waited. Prism instead stages encrypted stems during one listen. It requires a fresh player position near the beginning, periodic playhead checks, a terminal event consistent with the song duration, and full input and output counts. The worker can finish the last queued samples after the player moves on. Pauses preserve staging only when the same timeline continues. Skipping, seeking, losing input, changing model or stopping Prism before completion discards staging. Prism never joins fragments from different listens.

Player metadata and position checks are approximate. They cannot certify decoder boundaries. A missing position, early crossfade, duration mismatch or uncertain ending can prevent a save. Replay still requires acoustic verification. Older service versions without evidence of completion remain unavailable for replay. A later matching track ID and duration allow Prism to discard a clearly short version. A successful whole pass can replace an unverified version. Storage totals and stored song counts include every listed version. Ready for Replay counts only complete, unexpired versions. A song with multiple versions counts once in each applicable song total.

Service entries retain the seven-day limit including pins. Offline playback, export and prefetching remain unavailable. The original release gates below still apply to distribution. The permission drafts remain unsent.

On a repeat listen, Prism can reuse separated stems once it verifies the recording and position. The listener keeps control of the mix. Identification takes time, and earlier live processing may have left a delay. The promise is to remove the need for another separation pass on an ordinary hit.

See the [glossary](GLOSSARY.md) and the decisions on [identity](docs/adr/0001-verify-recording-and-position.md), [storage](docs/adr/0002-store-complete-stems.md), [timing](docs/adr/0003-preserve-playback-timing.md), [Original](docs/adr/0004-limit-audio-retention.md) and [permissions](docs/adr/0005-gate-persistent-replay.md). Q numbers trace the 52 approved interview answers.

## Apple Music song transitions

With transitions off, Music can announce the next track before or after its first samples arrive. Prism uses two consistent moving playhead readings to estimate the start in retained audio. A distinct onset near that estimate can refine the boundary. When Music announces a track early, Prism excludes the preceding song’s queued samples from the new recording. A new track ID alone cannot close a song. Prism waits for the terminal notification and the full separated output. This recovery affects only what gets saved. It does not rewind playback.

When Music has song transitions enabled (Crossfade or AutoMix), Prism temporarily uses Continuous Playback and keeps the separation model ready. Your saved preference stays unchanged. The tap receives both songs in one signal. Prism processes that blend live, keeps your mixer settings and can resume an existing complete version once the incoming recording matches. It skips new captures, rebuilds and upgrades in this mode, including for songs Music chooses to play without overlap. Turn off song transitions in Music before starting a full listen to save a new version.

Both mixer windows show an amber warning when Apple Music caching is enabled and Music has transitions on. The warning names Crossfade and its duration or AutoMix when known. Collapse it to a footer icon in both windows, or expand How to disable for instructions. Prism never changes Music settings.

Prism checks Music's preferences every two seconds while Music is selected, when a panel opens and on player notifications. It reads the master song transitions preference, with the legacy Crossfade preference as a fallback. These are best-effort hints. Near a song change a pause notification can be superseded within 180 ms. Explicit controls in Prism bypass that delay. Prism never starts Music in response to a pause or silence. If Music reports playback but stops advancing, check the player directly.

## Music EQ compatibility

Prism checks Music’s global EQ while monitoring Apple Music. With EQ on, each saved version records the preset name and a fingerprint of the preamp and ten band levels. EQ off has its own versions. Matching EQ is only a prerequisite. Prism still checks the incoming audio before and during replay. Turning EQ off can improve consistency.

Changing EQ during a song interrupts caching and leaves that listen live. Start the song again to use the new setting. When Prism cannot read EQ it uses live processing. Earlier Apple Music versions without EQ information remain visible and count toward storage until removed or expired. They cannot replay. Pins and rebuild requests apply to a single model and EQ combination. Spotify and local files do not use Music’s EQ.

## Independent model versions · 19 December 2026

The mixer uses the selected model. Switching keeps existing versions, shows the number of songs available for that model and falls back to live separation on a miss. A synchronized transition can blend the two cached versions when both verify against the incoming audio. The model still needs to load and the tap may restart. BS-RoFormer presets share one quality ladder. On a verified hit, a higher requested preset can replace a lower preset after processing the entire song. A lower preset never automatically replaces a higher one.

Settings → Cache counts songs by source and track ID and versions by stored entry. All versions share the same storage budget. Pinning normally protects one version. Pin All Versions applies to the versions already present. Clearing one model leaves the other model available. Weight changes invalidate incompatible versions on lookup while retaining applicable pin preferences.

BS-RoFormer and Inst HQ3 separate the same recording differently. Matching the recording and timing cannot establish that a listener prefers one result. Switching models never schedules a conversion, transfers a pin or deletes a version. On a miss, the selected model processes the source and can save its own complete version. If storage fills, Prism evicts the least recently played unpinned versions across both models. Each service version expires seven days after its own creation, even if pinned. Upgrading the same model preserves the original deadline.

Local playback keeps the chosen file URL in memory while the file is loaded. Select another model and choose **Load with** to reuse or prepare that version from the file. Selecting a model alone starts no background processing. On opening an older catalog Prism cancels outstanding jobs, discards unfinished output and keeps the original and any completed versions that remain eligible. Already completed replacements cannot be undone.

## Playback contract

### Find and verify a recording

- **Q1, Q11, Q44.** Target Apple Music and Spotify separately. Each has its own enable switch, entries and clear action. Exclude browsers, other applications and All Mac Audio from v1. Service availability depends on Q52.
- **Q14, Q24, Q34.** Look up candidates by source, track ID and model. Allow multiple recording fingerprints under that key. Match the tapped audio locally against the fingerprints, then refine position by cross-correlation with a compact reference. Automation permission can improve position estimates but remains optional. A track ID alone never authorizes playback.
- **Q35, Q36, Q37.** Preload the index, decryption resources and initial buffers when reliable upcoming metadata exists. Verify intensively at startup and periodically during stable playback. Reassess gain on volume changes, suspend output on mismatch, and invalidate lock on a confirmed track change. Wait through ambiguous introductions or return to live processing. Never choose a candidate by timeout.
- **Q9, Q38.** On seek or repeat, invalidate the old position and reacquire lock at the new one. Keep a bounded window of decoded audio and the current index for loops, repeat, pause and scrubbing. Support random access without decoding from the start.
- **Q23, Q25.** Compensate for capture gain and follow changes in source volume smoothly. Detect abrupt silence and honor mute immediately, independently of periodic verification. Resample from the separation rate for the current device and reacquire lock after a route change.

### Select the audible path

| State | What the listener hears | Exit condition |
| --- | --- | --- |
| Live | Normal separated output after priming | Eligible candidate or new track |
| Syncing | Valid queued audio from the prior segment if appropriate, otherwise silence | Verified lock or live fallback |
| Cached | Aligned stems through the existing mixer | Seek, mismatch, stop, source change or end |
| Recovery | Fade out uncertain audio and withhold stale frames | New lock or primed live output |

Capturing and upgrading are background activities. Neither changes which audio the mixer should play.

- **Q6, Q10, Q22.** Preserve mute, solo and levels during startup and recovery. Never fill a gap with the unprocessed mix. On a detected crossfade use live separation, reject contaminated captures and resume replay only on a verified single recording. A late detection can require buffering.
- **Q21, Q26, Q39, Q49.** Default to Instant Replay. Drain audible tails at natural transitions and keep the beginning heard during verification. Recover delay only during verified silence, sufficiently long pauses, explicit skips, seeks or restarts. Never speed up the music or drop audible samples to catch up. Offer Continuous Playback as an advanced option with a consistent buffer across hits and misses.
- **Q50.** Supply Original from transient incoming audio aligned to the audible position. Preserve the same delay as the stems when switching Original on or off. Do not reconstruct it by summing stems.

**Example.** A cached song ends and an uncached Studio track needs several seconds of priming. After that track, the next cached song can bypass inference but still play several seconds behind the source. If a later pause drains the queue, Prism can resume closer to the source. A 100 ms initial lock similarly leaves up to 100 ms of offset when preserving the opening.

## Recording and upgrades

- **Q2, Q7.** Support BS-RoFormer SW and Inst HQ3. Share BS-RoFormer entries across Responsive, Balanced and Studio in ascending quality order. Play the best valid entry immediately after lock. When the selected preset is better, process the current listen in parallel if resources allow. Replace only after validation, with no mid-song quality switch or downgrade.
- **Q3, Q27, Q28, Q29.** Require a verified start, uninterrupted coverage and verified end in one pass. A pause is acceptable if continuity survives. Reject partial starts, skips, seeks, gaps, repeated samples, contamination, compromised capture from clipping or prolonged mute, unexpected speed changes, uncertain boundaries, inference failures and model changes. Mixer changes leave capture intact. An output underrun matters to eligibility if recorded data was affected.
- **Q5, Q31.** Store independently seekable lossless stems and only the reference needed for synchronization. Keep the full dry mix transient. A deferred upgrade needs another eligible listen. Benchmark size, seek cost and encode load before choosing the codec and final default capacity.
- **Q19, Q30, Q51.** Skip inference on ordinary hits. Keep the selected model warm initially for misses. Release after configurable prolonged inactivity or memory pressure, with the timeout informed by reload benchmarks. Allow upgrades on power under normal conditions. Defer on battery by default and in Low Power Mode. Suspend under serious thermal pressure or missed audio deadlines and cancel under critical pressure. Discard an upgrade if suspension leaves a gap. Preserve ordinary replay.

## Storage and privacy

- **Q4, Q8, Q17.** Smart Cache is opt-in, local, persistent across restarts and has no export. Use authenticated encryption for stems and references with a device-local Keychain key. Exclude data from sync and backups where possible. Encryption does not confer content permissions.
- **Q12, Q13, Q33.** Start at 10 GB with 2, 5, 10, 25, 50 and 100 GB choices. Evict least recently played unpinned entries first, with no age expiry. Pins count toward capacity. Suspend writes when pins leave insufficient space or the disk is low. Limit automatic caching to 20 minutes per track by default, with 10, 20, 30, 60 and unlimited options subject to capacity.
- **Q18, Q32, Q46.** Validate model weights fingerprint, pipeline compatibility and audio format across app updates. Authenticate data before use. Stage writes separately and atomically promote a validated replacement. On corruption, discard the affected entry, recover live and rebuild on a later clean pass. At startup and during idle time reconcile missing files, abandoned writes, orphans, incompatible entries and accounting. Preserve valid pins. Interrupted upgrades must leave the last good entry intact.
- **Q45.** Keep identities, fingerprints, listening history and metrics on device. Include only anonymous aggregate performance data in diagnostics the listener explicitly shares.

### Proposed implementation boundaries

The [verification guide](Tests/REPLAY.md) describes how to exercise the local prototype. Live subscription capture still lacks independently verified boundaries.

1. [NowPlaying](Prism/Sources/Engine/NowPlaying.swift#L82) supplies candidates. Music notifications omit position and Spotify can announce the next track early. Use audio continuity to establish boundaries. If the prototype cannot prove a clean start or end, skip promotion.
2. [StreamingSeparator](Packages/StemSeparation/Sources/StemSeparation/StreamingSeparator.swift#L215) supplies aligned planar stems and dry audio. In [LiveEngine](Prism/Sources/Engine/LiveEngine.swift#L491), reject failed and stale blocks before handing model-rate data to a bounded background writer. If the writer falls behind, abandon capture to protect playback.
3. A background reader authenticates, decodes and resamples ahead of playback. Keep one producer for the output ring. Tag queued work by playback generation so a seek or model change invalidates stale work. Keep storage, allocation, cryptography and matching outside the audio callback.
4. Separate live [priming](Prism/Sources/Engine/LiveEngine.swift#L741) from cached readiness. Reuse [mixing](Prism/Sources/Engine/LiveEngine.swift#L767) and the [Original slot](Prism/Sources/Engine/PrismModel.swift#L412). Preserve input history during sync so a failed match can prime live separation from the opening.

A proposed versioned manifest associates source, track, recording fingerprint, model and quality with compatibility fields, frame count, rate, channel layout, seek index, reference, integrity data, pin state, last play and size. Validate chunk boundaries, gain tracking, lock thresholds, key recovery behavior and storage overhead in the prototype before freezing the format.

## Listener controls

- **Q15, Q16.** Keep the mixer compact. Show Live, Syncing, Cached, Caching or Upgrading near performance information. Settings → Cache includes enablement, usage, capacity, count, search, artist, model, quality, size, pinning, deletion, clear all, hit rate and estimated processing time saved.
- **Q41, Q42.** Introduce Instant Replay (Beta) disabled by default. Explain storage, benefits and limitations. Offer Process Live for temporary bypass, Rebuild Cache for safe replacement, Pin Song, Remove from Cache and Never Cache This Song. Remove Beta only after validation.
- **Q43.** On disable, offer Disable and Keep Cache, which stops cache reads and writes, or Disable and Delete Cache, which requires confirmation and removes cached audio, fingerprints and associated metadata.

## Acceptance and rollout

**Q20, Q40.** Targets below require measurement. Report hardware, source, model, preset, device rate, library size and test counts. Separate cold and warm results. Record ambiguous cases, misses, fallback frequency and inherited playback delay alongside successful lock times.

| Measure | Target |
| --- | --- |
| Candidate lookup | Under 10 ms |
| Ordinary cached startup and seek to correct output | P95 at most 150 ms each |
| Additional separation delay after lock | 0 ms, with device latency and existing offset reported separately |
| Ordinary hit | No inference, CPU under 5% of one core |
| Active replay | Under 100 MB additional RAM |
| First listen | Under 5% processing overhead versus caching disabled |
| Fader response | Next available audio buffer |
| Incorrect recordings or muted stems exposed | Zero occurrences in the validation suite |

**Q47, Q52.** Keep implementation behind a feature flag. Advance each phase only after its checks pass.

1. Prove identity, position, rejection of ambiguous matches and clean boundaries using authorized local recordings.
2. Benchmark lossless random access and storage, test encryption, corruption and interrupted writes.
3. Integrate real-time mixing and verify timing, Original alignment, faders, seeks, recovery and both playback modes.
4. Integrate each approved service independently. Keep persistent subscription caching disabled pending source-specific permission review.
5. Exercise resource limits, pinning, eviction and safe quality upgrades under load.
6. Validate settings, indicators, exclusions, deletion and diagnostic privacy.
7. Run the full regression and performance suite. Record measurements before making performance claims.
8. Release an opt-in Beta only after content-rights review and successful validation.

**Q48.** Use at least 100 distinct recordings spanning short and long tracks, classical, electronic, acoustic and vocal-heavy music, silent introductions and repetitive sections. Include alternate masters, volume and sample-rate changes, loops, pauses, seeks, device changes, crossfades, mixed playlists, crashes, interrupted writes, extended playback, battery and thermal conditions. Verify that replay preserves the user's mix throughout transitions.
