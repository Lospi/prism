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
Prism’s optional feature for saving and reusing separated recordings on the listener’s device.
_Avoid_: Instant Replay, downloads, music library

**Caching**:
Live processing during which Prism is attempting to save a complete version. The version becomes available only after a successful save.
_Avoid_: Cached playback

**Cached playback**:
Playback in which the listener hears a mix made from previously saved stems.
_Avoid_: Saved recording, cache lookup

**Live processing**:
Separation of incoming audio to produce the stems the listener hears during the current listen.
_Avoid_: Cache miss, rebuild

**Clean pass**:
A complete listen from beginning to end with verified continuity and no contamination. A pause can preserve continuity.
_Avoid_: Listening session

**Sync lock**:
A verified match between the incoming recording and a specific playback position in a saved version.
_Avoid_: Track match

**Uninterrupted listen**:
Playback of one track with one separation model until a track change, restart, seek or model switch. A pause followed by a resume at the same position continues the same listen.
_Avoid_: Clean pass, listening session

**Instant Replay**:
The playback mode that minimizes delay on cached songs and allows a buffering pause when live processing resumes.
_Avoid_: Zero-latency playback

**Continuous Playback**:
The playback mode that keeps a consistent delay across cached and uncached tracks for the selected model and latency preset.
_Avoid_: Guaranteed gapless playback

**Saved version**:
The complete stems saved for a track from one source using one separation model.
_Avoid_: Latency preset, mix preset

**Rebuild**:
A listener-requested replacement of a saved version during a later clean pass.
_Avoid_: Automatic upgrade, model migration

**Pinned version**:
A saved version protected from automatic eviction for space until it expires or the listener unpins it.
_Avoid_: Pinned song, permanent download

**Excluded track**:
A track the listener has chosen to keep out of Smart Cache across all models for its source.
_Avoid_: Removed version

**Local recording**:
A DRM-free audio file the listener selects and has permission to process.
_Avoid_: Subscription download
