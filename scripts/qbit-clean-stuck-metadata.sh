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

# Import episodes Sonarr downloaded but blocked only because it misread the
# pack's name ("was not found in the grabbed release"). Limited to regular-season
# episodes that have no file yet, so nothing in the library is replaced.
import_blocked() {
  local name="$1" url="$2" key="$3" id sid title have files
  arr_api "$key" GET "${url}/api/v3/queue?page=1&pageSize=5000" | jq -r '
      [.records[] | select(.trackedDownloadState == "importBlocked" and .seriesId != null and .downloadId != null)
        | select([.statusMessages[]?.messages[]?] | any(contains("was not found in the grabbed release")))]
      | unique_by(.downloadId)[] | [.downloadId, .seriesId, .title] | @tsv' \
  | while IFS=$'\t' read -r id sid title; do
      have="$(arr_api "$key" GET "${url}/api/v3/episode?seriesId=${sid}" </dev/null | jq -c '[.[] | select(.hasFile) | .id]')"
      files="$(arr_api "$key" GET "${url}/api/v3/manualimport?downloadId=${id}&filterExistingFiles=false" </dev/null \
        | jq -c --argjson have "$have" --argjson sid "$sid" --arg d "$id" '
          [.[] | select((.episodes | length) > 0
              and (.episodes | all(.seasonNumber > 0 and (.id as $e | $have | index($e) | not)))
              and (.rejections | all(.reason | contains("was not found in the grabbed release"))))
            | {path, seriesId: $sid, episodeIds: [.episodes[].id], quality, languages, releaseGroup, downloadId: $d}]')"
      [ "$files" != "[]" ] || continue
      if [ "${DRY_RUN:-0}" = 1 ]; then log "qbit-clean: ${name}: would import $(jq length <<<"$files") missing episode(s) from: ${title}"; continue; fi
      arr_api "$key" POST "${url}/api/v3/command" -H 'Content-Type: application/json' \
        -d "$(jq -c '{name: "ManualImport", importMode: "copy", files: .}' <<<"$files")" </dev/null >/dev/null
      log "qbit-clean: ${name}: importing $(jq length <<<"$files") missing episode(s) from: ${title}"
    done
}
import_blocked Sonarr http://172.20.0.10:8989 "${SONARR_API_KEY:-}" || log "qbit-clean: Sonarr blocked-import step failed"
import_blocked Sonarr-Anime http://172.20.0.11:8989 "${SONARR_ANIME_API_KEY:-}" || log "qbit-clean: Sonarr-Anime blocked-import step failed"

# Finished torrents that Sonarr/Radarr will not remove themselves (import
# blocked, series moved to the other instance, or rejected for missing English
# subtitles). Delete one only when the library has everything in it: each video
# is hardlinked into the library, or the app has a file for every episode/movie
# in it (an upgrade replaced the link). Anything else is kept and logged.
in_library() {
  local path="$1" title="$2" videos unlinked app url key
  videos="$(find "$path" -type f \( -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.avi' -o -iname '*.ts' \) \
    ! -iname '*sample*' -printf '%n\n')" || return 1
  [ -n "$videos" ] || return 1
  unlinked="$(grep -cx 1 <<<"$videos" || true)"
  [ "$unlinked" -gt 0 ] || return 0
  for app in \
    "http://172.20.0.10:8989|${SONARR_API_KEY:-}" \
    "http://172.20.0.11:8989|${SONARR_ANIME_API_KEY:-}" \
    "http://172.20.0.12:7878|${RADARR_API_KEY:-}"; do
    IFS='|' read -r url key <<<"$app"
    [ -n "$key" ] || continue
    arr_api "$key" GET "${url}/api/v3/parse" -G --data-urlencode "title=${title}" </dev/null \
      | jq -e --argjson n "$(wc -l <<<"$videos")" '
          ((.episodes // []) | length >= $n and all(.hasFile))
          or ($n == 1 and .movie.hasFile == true)' >/dev/null && return 0
  done
  return 1
}

# One idle hour leaves normal removals to Sonarr/Radarr.
# shellcheck disable=SC2016
finished="$(qbit_api GET torrents/info | jq -r --argjson now "$now" '.[]
  | select(.state == "stoppedUP" and .progress == 1 and .max_ratio >= 0
      and .ratio >= .max_ratio - 0.001 and ($now - .last_activity) >= 3600)
  | [.hash, (.tags | split(", ") | index("rejected") != null), .content_path, .name] | @tsv')"
while IFS=$'\t' read -r hash rejected path title; do
  [ -n "$hash" ] || continue
  if [ "$rejected" != true ] && ! in_library "$path" "$title"; then
    log "qbit-clean: KEPT, finished but not fully in the library: ${title}"
  elif [ "${DRY_RUN:-0}" = 1 ]; then
    log "qbit-clean: would remove finished: ${title}"
  else
    qbit_api POST torrents/delete --data-urlencode "hashes=${hash}" -d deleteFiles=true </dev/null >/dev/null
    log "qbit-clean: removed finished: ${title}"
  fi
done <<<"$finished"
