# Prism

Prism separates music into independently adjustable parts during playback. These terms distinguish what the listener hears from what Prism can reuse on a later listen.

## Language

### Music and mixing

**Source**:
The application or audio feed the listener selects in Prism.
_Avoid_: Instrument, stem

**Track**:
A song or other program identified within a source. A single track can have several recordings.
_Avoid_: Recording, file

**Recording**:
A particular audible version of a track, such as a stereo master or a different spatial mix.
_Avoid_: Track ID

**Stem**:
An independently adjustable part of a recording, such as vocals or drums.
_Avoid_: Stereo channel

**Original**:
The source mix as heard before separation and stem adjustments.
_Avoid_: Sum of stems

**Mix preset**:
A named combination of stem levels that changes what the listener hears.
_Avoid_: Latency preset

**Latency preset**:
A choice of separation delay and processing context, such as Responsive, Balanced or Studio.
_Avoid_: Mix preset

### Replay

**Smart Cache**:
The listener’s local collection of reusable separated recordings.
_Avoid_: Downloads, music library

**Clean pass**:
A complete listen from beginning to end with verified continuity and no contamination. A pause can preserve continuity.
_Avoid_: Listening session

**Sync lock**:
A verified match between the incoming recording and a specific playback position in a saved version.
_Avoid_: Track match

**Instant Replay**:
The playback mode that minimizes delay on repeated listens while preserving audible content.
_Avoid_: Zero-latency playback

**Continuous Playback**:
The playback mode that favors steady timing across cached and uncached tracks.
_Avoid_: Guaranteed gapless playback

**Quality upgrade**:
Replacement of a saved separation with a higher-quality separation of the same recording from a later clean pass.
_Avoid_: Mix change

**Pinned recording**:
A saved recording protected from automatic eviction for space.
_Avoid_: Permanent download

**Local recording**:
A DRM-free audio file the listener selects and has permission to process.
_Avoid_: Subscription download

**Provisional segment**:
A portion of a recording retained for later comparison. It is ineligible for replay until independently verified.
_Avoid_: Cache hit

**Verified segment**:
A portion whose recording and position have been confirmed on a separate pass. Confirmation covers only that portion.
_Avoid_: Clean pass
