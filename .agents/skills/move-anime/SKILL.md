---
name: move-anime
description: Move anime series that landed in the main Sonarr instance to Sonarr-Anime on the NixNAS, keeping files, hardlinks, and monitoring. Use when the user asks to move or fix misplaced anime series.
disable-model-invocation: true
---

# Move anime to Sonarr-Anime

Seerr sends every TV request to the default (main) Sonarr, so anime requests land there
(series type `anime`, folder under `/data/media/tv`). `scripts/move-anime.sh` moves them to
Sonarr-Anime. It runs on the NAS from the deployed repo checkout as `admin` (no root needed).

## Steps

1. Dry run and show the user the result:

   ```sh
   ssh nixnas 'bash /etc/nixos/scripts/move-anime.sh'
   ```

   Each candidate line says whether it would move (with file count and paths), only be
   removed from main (already in Sonarr-Anime), or is skipped (active downloads, or the
   target folder already exists). Candidates are main-Sonarr series of type `anime`, or
   Japanese series with the Anime genre.

2. Check the list with the user. Flag anything that does not look like Japanese anime, and
   any skipped series. Do not move series the user excludes.

3. Apply, either all candidates or chosen main-Sonarr ids:

   ```sh
   ssh nixnas 'bash /etc/nixos/scripts/move-anime.sh --apply'
   ssh nixnas 'bash /etc/nixos/scripts/move-anime.sh --apply 12 47'
   ```

4. Verify every moved line shows the same file count before and after, and that the
   unmonitored-episode counts match. If a count is lower, run a rescan of that series in
   Sonarr-Anime and check the folder under `/data/media/anime` before doing anything else.

5. Report: series moved, files per series, skipped series and why.

## What the script does per series

- Copies season monitoring and the list of unmonitored episodes.
- Deletes the series from main Sonarr with `deleteFiles=false` (files are kept).
- Renames `/data/media/tv/<folder>` to `/data/media/anime/<folder>` (same filesystem, so
  no copying and torrent hardlinks stay intact).
- Adds it to Sonarr-Anime with the `[Anime] Remux-1080p` profile and type `anime`, restores
  unmonitored episodes, and rescans.
- Afterwards queues a missing-episode search for each moved series and refreshes Jellyfin,
  where the show moves from the Shows library to the Anime library.

## Notes

- Sonarr-Anime's profile does not allow 2160p, so 4K web files may later be replaced by
  1080p Blu-ray releases.
- Series with active downloads are skipped because main Sonarr would lose track of the
  download; run the skill again once they finish.
- Never pass the API keys on a command line or print `/run/secrets/bootstrap_env`.
