# Separate local file identity from partial recording evidence

A selected local file provides exact decoder boundaries, so Prism can prepare a complete recording without waiting for real-time playback and recognize a renamed copy by content. For partial input, store provisional segments separately and verify them against an independent pass before reuse. This extends ADR 0002 without letting partial coverage promote a complete recording or authorize subscription capture.
