# Migrate complete versions once

A new playback policy does not require another separation pass for compatible recordings. Migrate the catalog once, preserving complete compatible versions, existing expiration dates, pins, exclusions and applicable preferences. Remove incomplete, unverified, expired and incompatible data only after successful migration.

## Failure and rollback

If migration fails, keep the previous data intact and use live processing. Retain a separate baseline beta for comparison and rollback during validation, then remove superseded playback code rather than maintain two engines.
