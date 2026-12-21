# Bound replay verification and recovery

Repeated searches can alternate between cached stems and live separation, causing audible gaps. Choose once per uninterrupted listen, monitor transport continuously, and check cached audio every five seconds. On significant discrepancies, suspend uncertain output and allow one bounded resynchronization attempt before committing to live processing.

## Scope

This refines [ADR 0001](0001-verify-recording-and-position.md) and [ADR 0008](0008-bound-cache-selection.md). User-selected local files with known identity and decoder position need no acoustic search. Retire the partial recording path from [ADR 0006](0006-local-recordings-and-segments.md) while retaining its local-file identity rule.
