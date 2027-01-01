#!/usr/bin/env bash
# Reject episodes without English subtitles and let Sonarr find another release.
#
# Sonarr only sees release titles before a download, so subtitle languages can
# only be checked on the imported file. A file is rejected when every subtitle
# track has a known language and none is English. Files with no subtitles or an
# unlabelled track (may be English or hardsubbed) are left alone, as are
# English-original shows with English audio.
#
# Rejecting = delete the library file, blocklist the release (which makes Sonarr
# search again), and tag its torrent "rejected" so qbit-clean removes it once it
# has seeded to its ratio.
# DRY_RUN=1 only lists. SERIES_IDS="3 8" limits the run to those series ids.
set -euo pipefail

QBIT_URL="http://172.20.0.3:8081"
DRY_RUN="${DRY_RUN:-0}"

log() { printf 'require-english: %s\n' "$*"; }

arr() {
  curl -fsS -m 120 --variable "k=${key}" --expand-header "X-Api-Key: {{k}}" \
    -H 'Content-Type: application/json' "${url}/api/v3/$1" "${@:2}" </dev/null
}

# stdin: ffprobe JSON. True only when subtitles exist, all are labelled, none English.
lacks_english() {
  jq -e '[.streams[]? | {l: (.tags.language // "und" | ascii_downcase), t: (.tags.title // "")}]
    | length > 0
      and all(.l != "und" and .l != "")
      and (any((.l | test("^en(g|$|-)")) or (.t | test("english"; "i"))) | not)' >/dev/null
}

if [ "${1:-}" = "--self-test" ]; then
  t() { if printf '%s' "$2" | lacks_english; then r=reject; else r=keep; fi
        [ "$r" = "$1" ] || { echo "FAIL: want $1, got $r: $2"; exit 1; }; }
  t reject '{"streams":[{"tags":{"language":"spa"}}]}'
  t reject '{"streams":[{"tags":{"language":"fre"}},{"tags":{"language":"fre","title":"Forced"}}]}'
  t keep   '{"streams":[{"tags":{"language":"fre"}},{"tags":{"language":"eng"}}]}'
  t keep   '{"streams":[{"tags":{"language":"en-US"}}]}'
  t keep   '{"streams":[{"tags":{"title":"English(US)"}},{"tags":{"language":"ger"}}]}'
  t keep   '{"streams":[{"tags":{"language":"spa"}},{}]}'
  t keep   '{"streams":[]}'
  echo "self-test: PASS"; exit 0
fi

# shellcheck disable=SC1091
. /run/secrets/bootstrap_env

for app in \
  "Sonarr|http://172.20.0.10:8989|${SONARR_API_KEY:-}" \
  "Sonarr-Anime|http://172.20.0.11:8989|${SONARR_ANIME_API_KEY:-}"; do
  IFS='|' read -r name url key <<<"$app"
  [ -n "$key" ] || continue
  series="$(arr series)" || { log "${name} unavailable; skipping"; continue; }

  while IFS=$'\t' read -r sid original title; do
    [ -z "${SERIES_IDS:-}" ] || [[ " ${SERIES_IDS} " == *" ${sid} "* ]] || continue
    # Cheap pre-filter on Sonarr's own media info; ffprobe then decides.
    suspects="$(arr "episodefile?seriesId=${sid}" | jq -r --arg o "$original" '.[]
      | (.mediaInfo.subtitles // "") as $s | (.mediaInfo.audioLanguages // "") as $a
      | select($s != "" and ($s | test("(^|[/ ])en"; "i") | not))
      | select(($o == "English" and ($a | test("(^|[/ ])en"; "i"))) | not)
      | [.id, .path] | @tsv')" || { log "${name}: ${title}: file list failed"; continue; }
    [ -n "$suspects" ] || continue

    bad="[]"
    while IFS=$'\t' read -r fid path; do
      compgen -G "$(printf '%q' "${path%.*}").en*" >/dev/null && continue
      probe="$(ffprobe -v error -select_streams s -show_entries stream=index:stream_tags=language,title \
        -of json "$path" </dev/null)" || continue
      lacks_english <<<"$probe" && bad="$(jq -c --argjson f "$fid" '. + [$f]' <<<"$bad")"
    done <<<"$suspects"
    n="$(jq length <<<"$bad")"
    [ "$n" -gt 0 ] || continue
    if [ "$DRY_RUN" = 1 ]; then log "${name}: ${title} (id ${sid}): would reject ${n} file(s)"; continue; fi

    # Releases these files came from. Series moved between instances have no history.
    episodes="$(arr "episode?seriesId=${sid}" | jq -c --argjson b "$bad" \
      '[.[] | select(.episodeFileId as $f | $b | index($f)) | {id, f: .episodeFileId}]')"
    history="$(arr "history/series?seriesId=${sid}")"
    sources="$(jq -c --argjson b "$bad" '. as $h
      | [.[] | select(.eventType == "downloadFolderImported" and .downloadId != null)
          | (.data.fileId // "0" | tonumber) as $f | select($b | index($f)) | {f: $f, d: .downloadId}]
      | group_by(.d) | map(.[0].d as $d | {d: $d, files: map(.f),
          grab: ([$h[] | select(.eventType == "grabbed" and .downloadId == $d) | .id][0])})
      | map(select(.grab != null))' <<<"$history")"

    arr episodefile/bulk -X DELETE -d "$(jq -c '{episodeFileIds: .}' <<<"$bad")" >/dev/null
    log "${name}: ${title}: rejected ${n} file(s) without English subtitles"
    while IFS=$'\t' read -r grab hash; do
      [ -n "$grab" ] || continue
      arr "history/failed/${grab}" -X POST >/dev/null
      curl -fsS -m 30 --variable "k=${QBIT_API_KEY:-}" --expand-header "Authorization: Bearer {{k}}" \
        --data-urlencode "hashes=${hash,,}" -d tags=rejected "${QBIT_URL}/api/v2/torrents/addTags" \
        </dev/null >/dev/null || log "could not tag torrent ${hash:0:8}"
    done < <(jq -r '.[] | [.grab, .d] | @tsv' <<<"$sources")
    # Blocklisting re-searches by itself; search the rest explicitly.
    rest="$(jq -c --argjson s "$sources" '($s | map(.files[])) as $done
      | [.[] | select(.f as $f | $done | index($f) | not) | .id]' <<<"$episodes")"
    [ "$rest" = "[]" ] || arr command -X POST -d "{\"name\":\"EpisodeSearch\",\"episodeIds\":${rest}}" >/dev/null
  done < <(jq -r '.[] | select(.statistics.episodeFileCount > 0)
    | [.id, (.originalLanguage.name // "Unknown"), .title] | @tsv' <<<"$series")
done
