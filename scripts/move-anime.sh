#!/usr/bin/env bash
# ================================================================
# move-anime — move anime series from main Sonarr to Sonarr-Anime.
#
# Seerr sends every request to the default (main) Sonarr, so anime lands
# there. This moves it: files stay on disk (the folder is renamed from
# /data/media/tv to /data/media/anime, same filesystem, hardlinks intact),
# season and episode monitoring is copied, and the anime profile is used.
#
# Usage (on the NAS, as admin or root):
#   move-anime.sh                 # dry run: list candidates and what would happen
#   move-anime.sh --apply         # move every candidate
#   move-anime.sh --apply ID...   # move only these main-Sonarr series ids
# Candidates: main-Sonarr series of type "anime", or Japanese with the Anime genre.
# Series with active downloads in main Sonarr are skipped (move them later).
# ================================================================
set -euo pipefail

S="http://172.20.0.10:8989/api/v3"
A="http://172.20.0.11:8989/api/v3"
ANIME_ROOT="/data/media/anime"
ANIME_PROFILE="[Anime] Remux-1080p"

# shellcheck disable=SC1091
. /run/secrets/bootstrap_env

s() { curl -fsS -m 120 --variable "k=${SONARR_API_KEY}" --expand-header "X-Api-Key: {{k}}" "$S/$1" "${@:2}"; }
a() { curl -fsS -m 120 --variable "k=${SONARR_ANIME_API_KEY}" --expand-header "X-Api-Key: {{k}}" "$A/$1" "${@:2}"; }
log() { printf '%s\n' "$*"; }

apply=0
if [ "${1:-}" = "--apply" ]; then apply=1; shift; fi

series="$(s series)"
# shellcheck disable=SC2016 # jq variables, not shell expansions.
candidates="$(jq -c '[.[] | select(.seriesType == "anime"
    or (.originalLanguage.name == "Japanese" and ((.genres | index("Anime")) != null)))
  | {id, title, tvdbId, path, files: .statistics.episodeFileCount}]' <<<"$series")"
if [ $# -gt 0 ]; then
  ids="$(printf '%s\n' "$@" | jq -R 'tonumber' | jq -sc '.')"
  candidates="$(jq -c --argjson ids "$ids" '[.[] | select(.id as $i | $ids | index($i))]' <<<"$candidates")"
fi

anime_tvdb="$(a series | jq -c '[.[].tvdbId]')"
busy="$(s 'queue?page=1&pageSize=1000' | jq -c '[.records[].seriesId] | unique')"
profile="$(a qualityprofile | jq -r --arg n "$ANIME_PROFILE" '.[] | select(.name == $n) | .id')"
[ -n "$profile" ] || { log "Sonarr-Anime has no quality profile named ${ANIME_PROFILE}"; exit 1; }

if [ "$(jq length <<<"$candidates")" -eq 0 ]; then
  log "No anime series in main Sonarr."
  exit 0
fi

moved="[]"
# shellcheck disable=SC2016
while IFS= read -r c; do
  id="$(jq -r .id <<<"$c")"; title="$(jq -r .title <<<"$c")"; tvdb="$(jq -r .tvdbId <<<"$c")"
  old="$(jq -r .path <<<"$c")"; new="${ANIME_ROOT}/$(basename "$old")"
  if jq -e --argjson i "$id" 'index($i)' <<<"$busy" >/dev/null; then
    log "[$title] SKIP: has active downloads in main Sonarr"; continue
  fi
  if jq -e --argjson t "$tvdb" 'index($t)' <<<"$anime_tvdb" >/dev/null; then
    action="already in Sonarr-Anime: remove from main only"
  elif [ -e "$new" ]; then
    log "[$title] SKIP: $new already exists"; continue
  else
    action="move $(jq -r .files <<<"$c") files: $old -> $new"
  fi
  if [ "$apply" = 0 ]; then log "[$title] (id $id) would $action"; continue; fi

  src="$(s "series/$id")"
  files_before="$(jq -r '.statistics.episodeFileCount' <<<"$src")"
  unmon="$(s "episode?seriesId=$id" | jq -c '[.[] | select(.monitored | not) | [.seasonNumber, .episodeNumber]]')"
  s "series/$id?deleteFiles=false&addImportListExclusion=false" -X DELETE >/dev/null

  if jq -e --argjson t "$tvdb" 'index($t)' <<<"$anime_tvdb" >/dev/null; then
    [ -d "$old" ] && [ -z "$(find "$old" -type f -print -quit)" ] && rm -r "$old"
    log "[$title] removed from main (already in Sonarr-Anime)"; continue
  fi
  [ -d "$old" ] && mv -n "$old" "$new"

  body="$(a "series/lookup?term=tvdb:$tvdb" | jq -c --argjson src "$src" --arg path "$new" \
    --arg root "$ANIME_ROOT" --argjson profile "$profile" '.[0]
    | .qualityProfileId = $profile | .rootFolderPath = $root | .path = $path
    | .seriesType = "anime" | .seasonFolder = true | .monitored = $src.monitored | .tags = []
    | .seasons = [.seasons[] | .seasonNumber as $n
        | .monitored = ([$src.seasons[] | select(.seasonNumber == $n) | .monitored][0] // true)]
    | .addOptions = {monitor: "all", searchForMissingEpisodes: false, searchForCutoffUnmetEpisodes: false}')"
  nid="$(a series -X POST -H 'Content-Type: application/json' -d "$body" | jq -r .id)"

  for _ in $(seq 1 60); do [ "$(a "episode?seriesId=$nid" | jq length)" -gt 0 ] && break; sleep 2; done
  eids="$(a "episode?seriesId=$nid" | jq -c --argjson u "$unmon" \
    '[.[] | select([.seasonNumber, .episodeNumber] as $k | $u | index([$k])) | .id]')"
  if [ "$eids" != "[]" ]; then
    a episode/monitor -X PUT -H 'Content-Type: application/json' \
      -d "{\"episodeIds\":$eids,\"monitored\":false}" >/dev/null
  fi
  a command -X POST -H 'Content-Type: application/json' -d "{\"name\":\"RescanSeries\",\"seriesId\":$nid}" >/dev/null
  f=0
  for _ in $(seq 1 30); do
    sleep 2; f="$(a "series/$nid" | jq -r '.statistics.episodeFileCount // 0')"
    [ "$f" -ge "$files_before" ] && break
  done
  log "[$title] moved: main $id -> anime $nid, files $files_before -> $f, unmonitored restored $(jq length <<<"$eids")/$(jq length <<<"$unmon")"
  moved="$(jq -c --argjson n "$nid" '. + [$n]' <<<"$moved")"
done < <(jq -c '.[]' <<<"$candidates")

[ "$apply" = 1 ] || { log "Dry run. Re-run with --apply to move."; exit 0; }

for nid in $(jq -r '.[]' <<<"$moved"); do
  a command -X POST -H 'Content-Type: application/json' \
    -d "{\"name\":\"MissingEpisodeSearch\",\"seriesId\":$nid,\"monitored\":true}" >/dev/null
done
[ "$moved" = "[]" ] || log "Queued missing-episode searches for $(jq length <<<"$moved") moved series."
curl -fsS -m 30 -o /dev/null -X POST \
  --variable "k=${JELLYFIN_API_KEY:-}" --expand-header 'Authorization: MediaBrowser Token="{{k}}"' \
  http://172.20.0.4:8096/Library/Refresh && log "Jellyfin library refresh started." \
  || log "Jellyfin refresh failed; it will pick up the change on its next scan."
