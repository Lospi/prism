# Keep the full original mix transient

The Original control needs the source mix because recombining stems can change the sound. Buffer and align incoming audio for Original, persist only a limited synchronization reference alongside the stems, and use a later live listen for quality upgrades. This trades unattended upgrades for lower storage use and less retained audio.

## Smart Cache amendment

[ADR 0010](0010-keep-model-versions-independent.md) retires automatic upgrades. Original remains transient.
