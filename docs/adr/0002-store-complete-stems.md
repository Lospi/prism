# Store complete lossless stems from clean passes

Partial recordings can run out mid-song and force several seconds of buffering. Store every stem before mixer adjustments at the separation rate, using lossless compression and promoting only complete, validated passes. This costs space but preserves remixing and allows a better BS-RoFormer pass to replace an earlier one across latency presets.

## Smart Cache amendment

[ADR 0010](0010-keep-model-versions-independent.md) replaces automatic quality upgrades with explicit rebuilds. Complete lossless storage still applies.
