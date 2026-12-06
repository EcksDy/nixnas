#!/usr/bin/env bash
# Remove dead torrents and let Sonarr/Radarr retry.
#
# Dead = stuck fetching metadata for MAX_AGE_SECONDS, stalled (no download
# activity) for STALLED_MAX_AGE_SECONDS, or completed without any importable
# file (fakes whose .exe qBittorrent excluded). A torrent tracked by Sonarr/Radarr is
# removed through that app's queue with blocklist + redownload, so the app
# searches for another release; deleting it only in qBittorrent would leave the
# episode/movie missing with no retry. Untracked torrents are deleted in qBit.
# Intended to be run by qbit-clean-stuck-metadata.service/timer.
set -euo pipefail

QBIT_URL="http://172.20.0.3:8081"
MAX_AGE_SECONDS="${QBIT_METADATA_MAX_AGE_SECONDS:-1800}"
STALLED_MAX_AGE_SECONDS="${QBIT_STALLED_MAX_AGE_SECONDS:-86400}"

# shellcheck disable=SC1091
. /run/secrets/bootstrap_env

log() { printf '%s\n' "$*"; }

qbit_api() {
  local method="$1" path="$2"; shift 2
  curl --silent --show-error --fail-with-body \
    --variable "apiKey=${QBIT_API_KEY:-}" \
    --expand-header "Authorization: Bearer {{apiKey}}" \
    -X "$method" "$@" "${QBIT_URL}/api/v2/${path}"
}

arr_api() {
  local key="$1" method="$2" url="$3"; shift 3
  curl --silent --show-error --fail-with-body -m 60 \
    --variable "apiKey=${key}" --expand-header "X-Api-Key: {{apiKey}}" \
    -X "$method" "$@" "$url"
}

if [ -z "${QBIT_API_KEY:-}" ]; then
  log "qbit-clean: no QBIT_API_KEY set; skipping"
  exit 0
fi

now="$(date +%s)"
# shellcheck disable=SC2016 # jq variables, not shell expansions.
dead="$(qbit_api GET torrents/info | jq -c \
  --argjson now "$now" --argjson meta_age "$MAX_AGE_SECONDS" --argjson stall_age "$STALLED_MAX_AGE_SECONDS" '
    [.[]
     | select(
         ((.state == "metaDL" or .state == "forcedMetaDL") and (.progress // 0) == 0
           and ($now - (.added_on // $now)) >= $meta_age)
         or (.state == "stalledDL"
           and ($now - (.added_on // $now)) >= $stall_age
           and ($now - (.last_activity // .added_on // $now)) >= $stall_age))
     | {hash: (.hash | ascii_upcase), name, state}]')"

log "qbit-clean: $(jq length <<<"$dead") dead torrent(s)"

handled="[]"
for app in \
  "Sonarr|http://172.20.0.10:8989|${SONARR_API_KEY:-}|includeUnknownSeriesItems=true" \
  "Sonarr-Anime|http://172.20.0.11:8989|${SONARR_ANIME_API_KEY:-}|includeUnknownSeriesItems=true" \
  "Radarr|http://172.20.0.12:7878|${RADARR_API_KEY:-}|includeUnknownMovieItems=true"; do
  IFS='|' read -r name url key extra <<<"$app"
  [ -n "$key" ] || continue
  queue="$(arr_api "$key" GET "${url}/api/v3/queue?page=1&pageSize=5000&${extra}" | jq -c '.records')" \
    || { log "qbit-clean: ${name} queue unavailable; skipping it"; continue; }
  # Queue records (one per episode for packs) of dead torrents, plus completed
  # fakes whose only files (e.g. .exe) qBittorrent excluded: the app waits on
  # those forever instead of trying another release.
  # shellcheck disable=SC2016
  matches="$(jq -c --argjson dead "$dead" '
    [.[] | select(.downloadId != null) | (.downloadId | ascii_upcase) as $h
     | select(($dead | any(.hash == $h))
         or ([.statusMessages[]?.messages[]?] | any(startswith("No files found are eligible for import"))))
     | {id, hash: $h, title}]' <<<"$queue")"
  [ "$matches" != "[]" ] || continue
  ids="$(jq -c '{ids: map(.id)}' <<<"$matches")"
  if arr_api "$key" DELETE "${url}/api/v3/queue/bulk?removeFromClient=true&blocklist=true&skipRedownload=false" \
      -H 'Content-Type: application/json' -d "$ids" >/dev/null; then
    jq -r --arg app "$name" 'unique_by(.hash)[] | "qbit-clean: \($app): blocklisted and re-searching: \(.title)"' <<<"$matches"
    handled="$(jq -c --argjson m "$matches" '. + ($m | map(.hash)) | unique' <<<"$handled")"
  else
    log "qbit-clean: ${name}: queue removal failed; falling back to qBittorrent delete"
  fi
done

# shellcheck disable=SC2016
rest="$(jq -c --argjson handled "$handled" '[.[] | select(.hash as $h | $handled | index($h) | not)]' <<<"$dead")"
if [ "$rest" != "[]" ]; then
  jq -r '.[] | "qbit-clean: untracked, deleting in qBittorrent: \(.name)"' <<<"$rest"
  qbit_api POST torrents/delete \
    --data-urlencode "hashes=$(jq -r 'map(.hash | ascii_downcase) | join("|")' <<<"$rest")" \
    --data-urlencode "deleteFiles=true" >/dev/null
fi
