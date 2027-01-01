# ================================================================
# qBittorrent cleanup + missing-media retries
#
# qbit-clean-stuck-metadata (every 30 min): removes dead torrents (no metadata
# after 30 min, stalled with no activity for 24 h, or completed fakes with no
# importable files). Torrents tracked by
# Sonarr/Radarr go through their queue with blocklist + redownload, so the app
# immediately searches for another release. Also removes torrents that finished
# seeding but that Sonarr/Radarr will not remove, once the library has their files.
#
# arr-require-english (hourly): rejects episodes whose subtitles do not include
# English and lets Sonarr find another release.
#
# arr-missing-search (every 2 days): Sonarr/Radarr only search on add and via
# RSS, so episodes/movies missed by dead torrents, indexer outages, or offline
# time stay missing. This re-searches all monitored missing items; Sonarr batches
# by season and starts with the least recently searched.
# ================================================================
{ config, lib, pkgs, ... }:
let
  hasSecret = builtins.pathExists ../../secrets/arr.yaml;
in
lib.mkIf hasSecret {
  systemd.services.qbit-clean-stuck-metadata = {
    description = "Remove dead qBittorrent torrents and let Sonarr/Radarr retry";
    after = [ "docker-qbittorrent.service" ];
    wants = [ "docker-qbittorrent.service" ];
    path = [ pkgs.curl pkgs.jq pkgs.coreutils pkgs.findutils pkgs.gnugrep ];
    serviceConfig = {
      Type = "oneshot";
      User = "media";
      Group = "media";
      Environment = [
        "QBIT_METADATA_MAX_AGE_SECONDS=1800"
        "QBIT_STALLED_MAX_AGE_SECONDS=86400"
      ];
    };
    script = builtins.readFile ../../scripts/qbit-clean-stuck-metadata.sh;
  };

  systemd.timers.qbit-clean-stuck-metadata = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "30min";
      Persistent = true;
    };
  };

  systemd.services.arr-require-english = {
    description = "Reject episodes without English subtitles";
    path = [ pkgs.curl pkgs.jq pkgs.coreutils pkgs.ffmpeg-headless ];
    serviceConfig = {
      Type = "oneshot";
      User = "media";
      Group = "media";
    };
    script = builtins.readFile ../../scripts/arr-require-english.sh;
  };

  systemd.timers.arr-require-english = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
    };
  };

  systemd.services.arr-missing-search = {
    description = "Search Sonarr/Radarr for monitored missing episodes and movies";
    path = [ pkgs.curl pkgs.coreutils ];
    serviceConfig = {
      Type = "oneshot";
      User = "media";
      Group = "media";
    };
    script = ''
      set -euo pipefail
      . /run/secrets/bootstrap_env
      cmd() {
        curl -fsS -m 30 --variable "apiKey=$2" --expand-header "X-Api-Key: {{apiKey}}" \
          -H 'Content-Type: application/json' -d "$3" "$1/api/v3/command" >/dev/null \
          && echo "queued $3 on $1" || echo "WARN: $3 failed on $1"
      }
      cmd http://172.20.0.10:8989 "''${SONARR_API_KEY:-}" '{"name":"MissingEpisodeSearch","monitored":true}'
      cmd http://172.20.0.11:8989 "''${SONARR_ANIME_API_KEY:-}" '{"name":"MissingEpisodeSearch","monitored":true}'
      cmd http://172.20.0.12:7878 "''${RADARR_API_KEY:-}" '{"name":"MissingMoviesSearch"}'
    '';
  };

  systemd.timers.arr-missing-search = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-01/2 05:00:00";
      Persistent = true;
    };
  };
}
