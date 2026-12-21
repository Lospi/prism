# Bound cache selection to the start of each uninterrupted listen

Keep one complete saved version per source, track and separation model. Use metadata to find it and up to 500 ms of incoming audio to verify the recording and position. If there is no candidate, use live processing immediately. A failed match normally ends selection for that listen.

After an Apple Music jump, the transport event can precede the new audio. If the first window fails, process its 500 ms live and try once more with up to 500 ms of fresh audio. Require an independent match under the same rules. Finish the live opening before playing any cached frames. If both checks fail, continue live separation while searching four more non-overlapping 500 ms windows. This gives quiet or mixed openings time to clear without holding another two seconds of audio. Stop searching after three seconds of input. A match during live processing predicts a position only. Require a unique match with a verified onset, then verify the next 120 ms at that position before rendering cached audio. If confirmation fails or no window matches, stay live for this listen. Never extend the search to another selection.

## Playback

Monitor playback position and check the audio periodically instead of verifying every 60 ms. A meaningful discrepancy triggers full verification. A significant EQ mismatch requires live processing. Preserve the saved version for compatible listens or an explicit rebuild.

A seek, restart or track change permits a fresh selection. An ordinary resume preserves the existing mode after position verification.

## Consequences

The limit bounds audio collected for matching. Device buffering and model startup can still add delay. This policy trades some cache hits for predictable playback and avoids accumulating variants for different masters or EQ settings.
