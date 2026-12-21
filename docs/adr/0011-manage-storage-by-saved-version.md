# Manage storage by saved version

All models share a configurable 10 GB default budget. Evict the least recently played unpinned versions first. If pins leave too little room, skip the write and continue playback.

## Retention and exclusions

Offer pinning per version and remove the bulk pin action. Apple Music and Spotify versions expire seven days after creation, including pins. Explain this in settings. Local versions have no time-based expiration.

“Never Cache This Song” removes every version of that track for its source and prevents future saves across models. Let the listener reverse the exclusion in settings.

## Migration and display

Remove incomplete and unverified legacy versions automatically during migration. List only complete, compatible versions, grouped by source and track. Count each track once across models and show total storage and usage per model.

## Automatic limits

Remove the song duration and model idle timeout controls. Determine capture eligibility from available cache capacity and disk space while retaining internal resource limits. Release the model after 15 minutes idle or sooner under memory pressure.
