# Preserve audible content when playback delay changes

Waiting for sync lock or draining live separation creates delay that cannot always be recovered at normal speed. Instant Replay preserves audible samples and recovers delay at safe opportunities, while Continuous Playback retains a consistent buffer for smoother transitions. Both modes can skip inference on a verified hit.

## Smart Cache amendment

[ADR 0009](0009-keep-playback-timing-predictable.md) limits delay resets to explicit playback discontinuities.
