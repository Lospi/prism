# Keep model versions independent and rebuild only on request

Different separation models produce different stems. Keep one version per source, track and model under a shared storage limit. Switching models immediately starts a fresh playback selection for the chosen model without migrating or deleting any other version.

## Quality and compatibility

Changing a latency preset affects future live processing and leaves compatible saved versions usable. Remove automatic quality upgrades, their scheduler and the battery setting so cached playback avoids separation inference. This replaces the quality upgrade behavior described in [ADR 0002](0002-store-complete-stems.md) and [ADR 0004](0004-limit-audio-retention.md).

Invalidate versions made with incompatible model weights and recreate them on later eligible listens. A model switch partway through a song does not qualify as a clean pass.

## Listener controls

**Use Live Processing for This Listen** bypasses the saved version without replacing it. Normal selection resumes on the next listen.

**Rebuild on Next Play** requests a replacement during the next complete eligible listen. Preserve the previous version until the replacement succeeds.
