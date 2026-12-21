# Keep playback timing predictable across songs

Default to Continuous Playback so cached and live songs share the delay required by the selected model and latency preset. Cached playback still saves inference work. Offer Instant Replay as an explicit choice and explain that starting live processing after a cached song can interrupt playback while the buffer fills.

## Timing and transitions

This narrows the delay recovery policy in [ADR 0003](0003-preserve-playback-timing.md). Preserve playback speed and all audio, including silence. Reset accumulated delay only at an explicit discontinuity such as a seek or skip.

While Crossfade or AutoMix is enabled, process audio live and suspend both cache reads for playback and new captures. Blends can contain multiple recordings, so show a discreet explanation in Prism and retain existing saved versions.

## Model memory

Keep the selected separation model loaded during active listening so a cache miss avoids a cold start. Release it after playback becomes idle or under memory pressure. Keeping weights resident does not require running inference.
