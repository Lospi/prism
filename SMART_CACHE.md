# Prism Smart Cache

**Experimental and frozen.** See the [investigation and decision record](docs/smart-cache-investigation.md) before resuming development. Keep this branch out of `next`.

This is the target behavior agreed in rounds 1–7. The [earlier beta design](INSTANT_REPLAY.md) describes the baseline. This document does not claim the changes have shipped. See the [glossary](GLOSSARY.md) for terms.

Prioritize uninterrupted listening, then lower delay, then exact agreement with a fresh separation. Always honor the listener’s mix. A brief gap is preferable to revealing a muted stem. Apple Music and Spotify control playback. Prism never advances a song independently.

## Playback decisions

One worker owns the decision for each uninterrupted listen. A track change, restart, explicit seek or model switch starts a new selection. Preserve the existing mode on pause and resume if the position still agrees. Never use a late cache hit to switch a live listen back to cached playback.

| State | Behavior | Exit |
| --- | --- | --- |
| Checking | Find the selected model’s version. For service audio, confirm recording and position using at most 500 ms of incoming audio. Preserve pending samples in order. | A unique verified match selects Cached. A miss selects Caching only if a complete capture is eligible, otherwise Live. |
| Cached | Mix saved stems with transient, aligned Original. Run no separation inference. Monitor transport continuously and check audio every five seconds. | On a significant discrepancy, withhold uncertain stems. Allow one bounded position check. Resume Cached if verified, otherwise stay Live. |
| Live | Separate incoming audio without saving. | Stay live until a new selection. Do not search in the background. |
| Caching | Separate incoming audio and stage a complete version. | Publish only after a clean pass. On failure, discard staging and continue Live. |

Checking is internal. Do not wait for audio when no compatible candidate exists. Metadata alone cannot establish sync lock. A significant EQ mismatch keeps the existing version and selects Live without compensation. Never substitute the dry mix for muted stems. React immediately to known track changes, stops, revoked access or invalid data, regardless of the periodic check schedule.

When Crossfade or AutoMix is enabled, use Live only. Explain why, keep existing versions, and resume normal selection at the next eligible start after transitions are disabled. Never change Music settings.

For selected DRM-free local files, use content identity and exact decoder position. Share storage and management, bypass service acoustic matching, and preserve local preparation from the original file.

## Timing

- **Continuous Playback** is the default for new users. Keep delay consistent for the selected model and preset across cached and uncached tracks.
- **Instant Replay** minimizes delay on cache hits. Settings estimates the wait for each preset when returning to live processing with an empty queue. Recent processing times for the current power and thermal conditions inform the estimate. Buffered audio can shorten the wait.
- After an explicit jump, the worker can verify and play the new recording while a discarded live inference finishes. Keep a single writer for playback and wait before using the model again. Preserve any final block still needed to finish a complete capture.
- A skip from verified Instant Replay keeps eligibility for reduced buffering until the first live frames play. Discard old audio on each jump. For Studio, reassess stale timings after at least 12 seconds without inference and a fresh measurement at or below 65% of the step. Keep the conservative policy on battery, under system pressure or after overload. A recent slowdown still warrants extra reserve even when the first new measurement is fast.
- Preserve speed, silence and audible samples. Reset accumulated delay only on explicit discontinuities such as a skip or seek.
- Keep model weights resident during active listening. Release after 15 minutes idle or earlier under memory pressure. Remove the idle timeout control.

## Saving and replacement

Keep one complete version per source, track and model. Validate weights and recording compatibility. A model change starts fresh selection and leaves other models’ versions intact. A latency preset change affects future live separation. Never schedule a quality upgrade during cached playback.

A service capture needs a verified start, continuous input, a trustworthy end and complete separated output. A pause can preserve continuity. A mid-song switch, seek, premature skip or missing input cannot publish an incomplete version. Never join partial listens. Allow queued output from a completed song to finish safely.

**Use Live Processing for This Listen** bypasses the version once. **Rebuild on Next Play** queues replacement for the next complete eligible listen. Preserve the previous usable version until successful replacement, subject to expiry. Incompatible weights invalidate the affected version. Recreate it naturally without batch reprocessing.

## Storage and privacy

Smart Cache defaults off. Require separate source opt-ins. Keep existing encryption, device-local keys, backup exclusion and distribution gates under [ADR 0005](docs/adr/0005-gate-persistent-replay.md). Service replay requires active authorized playback. No export, prefetching or standalone service playback. Persist lossless pre-mixer stems and a limited sync reference. Keep Original transient.

- Share a configurable 10 GB default budget across models. Evict least recently played unpinned versions first. Skip writes if pins leave insufficient space.
- Keep seven-day expiry from creation for service versions, including pins. Local versions have no time expiry. Pin individual versions only.
- Replace the duration setting with capacity, free-space and internal resource checks.
- **Never Cache This Song** removes every model version for the track on its source and prevents new saves until reversed.

## Interface

Use **Smart Cache** for the feature and reserve the mode names for timing. Both mixer windows show Live, Caching or Cached according to actual output and save activity. Explain the reason on click or hover. Keep transient matching states internal. Offer applicable actions only, including the two playback actions above, Pin or Unpin Version, Remove Saved Version, Never Cache This Song and Smart Cache Settings.

| Settings section | Contents |
| --- | --- |
| Smart Cache | Enable and source permissions |
| Playback | Continuous Playback or Instant Replay and buffering tradeoff |
| Storage | Usage, capacity, usage by model and expiry explanation |
| Saved Songs | Usable versions grouped by source and track, unique counts, search, model filter, version actions and clearing |
| Excluded Songs | Review and restore exclusions |

Keep hit rate, estimated processing time saved, sync failures, latency and interruptions in performance diagnostics. Distinguish verification retries from actual changes in output.

## Implementation plan

| Phase | Work | Evidence required before proceeding |
| --- | --- | --- |
| 1. Baseline | Retain the phase-recovery beta separately. Record matched test inputs, model, preset, EQ, output rate, timing mode and performance. Create isolated catalog fixtures. | Repeatable baseline and rollback rehearsal using copied test data. |
| 2. Selection | Replace competing searches in ReplayControl, ReplayPipeline and ReplayReader with the four states. Preserve the matcher, local decoder and encrypted storage. | Deterministic transition tests including silence, EQ, wrong masters, seeks, pauses, model changes, revocation and failed saves. |
| 3. Timing | Integrate both modes in LiveEngine. Handle natural boundaries, transition settings and model residency. | Verify no skipped or duplicated audio, no muted leakage, and no automatic separation on hits. |
| 4. Catalog | Implement version eligibility, queued rebuilds, exclusions and one-time migration. | Reopen and repeat migration, inject failures, test expiry, pins, budget pressure and replacement. |
| 5. Interface | Update both mixer surfaces, settings, accessibility labels and diagnostics. | Compare displayed state with rendered audio and actual inference. Check opt-ins and applicable preferences survive restart. |
| 6. Validation and removal | Run the acceptance matrix below. After passing, remove superseded code and repeat the checks against the final build. | Document results and outstanding device coverage. Keep one production playback architecture. |

### Migration and rollback

Validate the existing catalog before changing it. Stage the new catalog with complete compatible versions, original expiration dates, pins, exclusions and applicable preferences. Verify the staged result before switching catalogs. On failure, leave old data intact and continue live. Only after success reclaim incomplete, unverified, expired and incompatible data. A second run must not duplicate versions or renew expiry.

Keep the baseline app separate. A previous binary alone cannot restore deleted entries. Use isolated copies for migration and rollback tests, and verify backward readability before pointing an older build at a migrated catalog.

### Removal checklist

Retire automatic upgrades and scheduling, partial segment storage and reconstruction, background cache acquisition, continuous 60 ms matching, cached crossfade handling, cross-model migration and obsolete settings. Retain complete-song boundary validation, source permissions, acoustic identification, lossless encrypted storage and model-specific engines. Keep historical tests that protect these invariants.

## Acceptance matrix

| Measure | Target |
| --- | --- |
| Eligible starts selecting cached playback under unchanged conditions | At least 99% |
| Incorrect recording matches | Zero observed |
| Initial verification | At most 500 ms of incoming audio |
| Instant Replay startup on hits | 750 ms or less at p95 |
| Separation inference during cached playback | Zero |
| Eligible listens unexpectedly switching to live | Under 1% |
| Continuous Playback transition interruptions | Zero in validation |
| Muted stem leakage or published incomplete songs | Zero observed |

Count eligibility before observing the match result. Include failed matches in the hit-rate denominator. Separate explicit user actions from unexpected fallbacks. Report verification time, time to first rendered output and interruption duration independently. Keep both timing modes separate.

1. Run automated selection, storage, migration, expiration, rollback and failure tests.
2. Exercise at least 100 recordings across sample rates, EQ changes, silence and seeks. Include wrong recordings and spliced openings as negative controls.
3. Exercise actual Apple Music repeats, skips, pauses, model switches and at least 20 natural transitions. Cover both timing modes and verify the live-only transition rule. Record Spotify desktop as pending until available.
4. Compare CPU, GPU, memory, latency and interruptions against the baseline under matched conditions. Report sample counts and failures alongside percentiles. No offline result substitutes for live acceptance.

## Decision map

| Interview | Decisions |
| --- | --- |
| Q1–6 | [Playback priorities](docs/adr/0007-prefer-stable-playback.md) |
| Q7–12 | [Selection and recording identity](docs/adr/0008-bound-cache-selection.md) |
| Q13–18 | [Timing](docs/adr/0009-keep-playback-timing-predictable.md) |
| Q19–25 | [Model versions](docs/adr/0010-keep-model-versions-independent.md) |
| Q26–33 | [Storage](docs/adr/0011-manage-storage-by-saved-version.md) |
| Q34–40 | [Interface](docs/adr/0012-show-what-the-listener-hears.md) |
| Q41–48 | [Verification](docs/adr/0013-bound-replay-verification.md) and [migration](docs/adr/0014-migrate-complete-versions-once.md) |
