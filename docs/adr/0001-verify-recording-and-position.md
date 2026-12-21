# Verify the recording and position before replay

A source can announce a track early, omit its position or supply multiple masters under one ID. Keep Apple Music and Spotify entries separate, use metadata to find candidates, then verify the recording and position locally with acoustic fingerprints and waveform correlation. An ambiguous match warrants waiting or returning to live separation, even at the cost of a slower start.

## Smart Cache amendment

[ADR 0013](0013-bound-replay-verification.md) limits ongoing verification and recovery for services and distinguishes deterministic local playback.
