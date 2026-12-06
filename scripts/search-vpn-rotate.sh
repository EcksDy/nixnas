#!/usr/bin/env bash
# ================================================================
# search-vpn-rotate — move gluetun-search to another exit IP when a public
# indexer routed through it (Prowlarr tag `searchvpn`) has failed since the
# last rotation, e.g. a Cloudflare block or rate limit.
#
# Run by search-vpn-rotate.timer every 5 minutes; rotates at most once per
# COOLDOWN. After rotating, re-tests the failed indexers so Prowlarr lifts
# their backoff on the new IP.
# ================================================================
set -euo pipefail

STATE="${STATE_DIRECTORY:-/var/lib/search-vpn-rotate}"
COOLDOWN=1800
CONTROL="http://172.20.0.17:8000"
PROWLARR="http://172.20.0.3:9696/api/v1"

# shellcheck disable=SC1091
. /run/secrets/bootstrap_env
control_key="$(sed -n 's/.*"apikey":"\([^"]*\)".*/\1/p' /run/gluetun-search/control.env)"

prowlarr() { curl -fsS -m 30 -H "X-Api-Key: ${PROWLARR_API_KEY}" "$PROWLARR/$1" "${@:2}"; }
control() { curl -fsS -m 30 -H "X-API-Key: ${control_key}" "$CONTROL/$1" "${@:2}"; }
exit_ip() { control v1/publicip/ip | jq -r '.public_ip // empty'; }

now="$(date +%s)"
if [ ! -s "$STATE/last" ]; then
  echo "$now" > "$STATE/last"  # baseline: ignore failures from before the first run
  exit 0
fi
last="$(cat "$STATE/last")"

tag="$(prowlarr tag | jq -r '.[] | select(.label == "searchvpn") | .id')"
[ -n "$tag" ] || { echo "no searchvpn tag in Prowlarr; nothing routed"; exit 0; }
routed="$(prowlarr indexer | jq -c --argjson tag "$tag" '[.[] | select(.tags | index($tag)) | .id]')"

# Routed indexers whose most recent failure happened after the last rotation.
# shellcheck disable=SC2016 # jq variables, not shell expansions.
failing="$(prowlarr indexerstatus | jq -c --argjson ids "$routed" --argjson since "$last" '
  [.[] | select(.indexerId as $id | $ids | index($id))
       | select(.mostRecentFailure != null)
       | select((.mostRecentFailure | sub("\\.[0-9]+"; "") | sub("Z$"; "") + "Z" | fromdateiso8601) > $since)
       | .indexerId]')"
[ "$failing" != "[]" ] || exit 0

if (( now - last < COOLDOWN )); then
  echo "indexers ${failing} failing; rotation cooling down ($(( COOLDOWN - (now - last) ))s left)"
  exit 0
fi

old="$(exit_ip || true)"
echo "indexers ${failing} failing on exit ${old:-unknown}; rotating"
control v1/vpn/status -X PUT -H 'Content-Type: application/json' -d '{"status":"stopped"}' >/dev/null
control v1/vpn/status -X PUT -H 'Content-Type: application/json' -d '{"status":"running"}' >/dev/null
echo "$now" > "$STATE/last"

new=""
for _ in $(seq 1 60); do
  new="$(exit_ip 2>/dev/null || true)"
  [ -n "$new" ] && [ "$new" != "$old" ] && break
  sleep 2
done
echo "exit IP ${old:-unknown} -> ${new:-unknown}"

for id in $(jq -r '.[]' <<<"$failing"); do
  if prowlarr "indexer/$id" | prowlarr indexer/test -X POST -H 'Content-Type: application/json' -d @- >/dev/null; then
    echo "indexer ${id}: test passed on new exit"
  else
    echo "indexer ${id}: still failing on new exit"
  fi
done
