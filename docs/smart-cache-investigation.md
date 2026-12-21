# Smart Cache investigation

**Frozen on 21 December 2026.** Keep `feature/instant-replay` and its draft PR for review. Do not merge this experiment into `next`. Pause feature work until we decide whether to simplify subscription replay or keep only local-file caching. Track individual defects and follow-up experiments in the fork’s issues.

## Why stop here

The goal was to skip repeated separation while preserving uninterrupted playback and the listener’s mix. Prism can reuse saved stems, but a successful match alone tells us little about what the listener heard. Rapid navigation, delayed processing and completing a previous save can all overlap. The branch has yet to demonstrate predictable audio across those transitions.

For a local file, Prism knows the content hash and decoder position. For Apple Music and Spotify, it receives tapped audio and separate player events. [ReplayPass](../Prism/Sources/Replay/ReplayPass.swift) checks start, continuity and end. [ReplayPipeline](../Prism/Sources/Replay/ReplayPipeline.swift) selects compatible versions, verifies incoming audio and falls back to live separation. [LiveEngine](../Prism/Sources/Engine/LiveEngine.swift) must keep the output supplied while those decisions change. Instant Replay reduces queued audio on a hit, leaving less time to prepare live stems on a miss. Continuous Playback retains more delay.

## What we measured

The following observations come from Apple Music on one Mac. The replay counts cover short starts, not full-song playback. Spotify desktop was unavailable.

| Test | Observation | Limit |
| --- | --- | --- |
| Two adjacent songs, Rock EQ | The original cache matched 4 of 4 Previous attempts and 0 of 3 Next attempts. Disabling EQ and reusing those versions yielded 0 of 7. | A setting change alone did not repair the existing cache. |
| Same pair, fresh isolated cache, EQ off throughout | Both full listens committed. The engine verified all 7 replays across both directions. | This small sample supports separating EQ configurations. It does not establish the cause of the directional difference. |
| EQ-aware beta, 11:48:11–12 local time | The first 500 ms failed verification with a level mismatch. A retry selected Cached. A skip followed 90 ms later, before engine confirmation. | Count this as a selection, not a sustained replay. |
| Rapid skips, 11:54:18–23 | A completed song took about 4.4 seconds after its end to commit. Two intervening listens ended without a writer. | The timing suggests contention. It does not prove that finalization blocked cache lookup. |
| Live playback, 11:54:30–48 | A new capture verified its opening. Output reported 12.05 seconds of latency and zero underruns. A device input discontinuity then cancelled the capture. | Engine latency is not a measurement of audible silence. The event does not distinguish a tap gap from input-buffer loss. |

An early skip should discard an incomplete capture. A gap during otherwise ordinary listening warrants separate investigation. Neither event alone establishes an EQ mismatch. Prior model-switch tests also show why underruns alone are insufficient. On an earlier 96 kHz route, gaps reached 2.12 seconds. After handoff changes, a preloaded 48 kHz switch-only run kept callback intervals below 13 ms. Cold starts and other routes remain open. See [test conditions and prior results](../Tests/REPLAY.md).

## What the branch preserves

- Complete captures only, bounded acoustic checks and retries, and live processing during Crossfade or AutoMix. Music EQ changes invalidate the current pass. Older versions without EQ information remain stored but cannot replay.
- Independent model and Music EQ versions share a 10 GB default limit. Service versions expire after seven days, including pins. More versions increase storage pressure. Measure bytes per minute and actual reuse before changing the budget.
- The encrypted vault, catalog, deterministic local-file preparation, output timing probes and regression fixtures are candidates for independent review. Local processing avoids the service boundary problem. Keep the [retention](adr/0004-limit-audio-retention.md) and [distribution](adr/0005-gate-persistent-replay.md) safeguards in any extraction.

## Decision before resuming

Compare live-only playback against one simpler alternative using the same queue, route, model and timing mode. Try one verification at song start with EQ and transitions off, then stay live on a miss. Include natural changes, rapid skips, cached-to-live transitions and cold model switches. Record capture commits, engine-confirmed hits, duration of verified output, time to first audible frame, gaps, lost input and storage use separately. Never substitute the original mix to conceal a gap when a stem is muted.

If the simpler path cannot preserve the live-only listening experience while saving meaningful processing time, retain local-file caching and leave subscription replay shelved. The [design](../SMART_CACHE.md) and [verification plan](../Tests/REPLAY.md) describe intended behavior and experiments. This freeze records the remaining uncertainty.
