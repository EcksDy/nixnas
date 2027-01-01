# ================================================================
# Recyclarr – TRaSH quality profiles / custom formats (config -> apps)
#
# Config is rendered declaratively from Nix and mounted read-only at
# /config/recyclarr.yml. API keys are NOT baked in — they use !env_var,
# sourced from /run/secrets/bootstrap_env passed to the container. Recyclarr v8
# uses guide-backed quality profiles by TRaSH ID (not legacy include templates).
#
# Recyclarr v9 runs as a server that syncs daily at midnight (its default).
# Manual sync:
#   docker exec recyclarr recyclarr sync
#
# Runs as media:media so /apps/config/recyclarr remains owned by the project
# media user, not by Recyclarr's default 1000:1000 container user.
# ================================================================
{ config, lib, pkgs, ... }:
let
  ml = import ./lib.nix { inherit config lib pkgs; };
  cfg = config.nixnas;
  hasSecret = builtins.pathExists ../../secrets/arr.yaml;

  # Declarative Recyclarr config. !env_var keeps keys out of the file.
  # Instance names must be globally unique across service types in Recyclarr v8.
  recyclarrYml = ''
    # Managed by NixOS (modules/media/recyclarr.nix). Do not edit in place.
    sonarr:
      sonarr-main:
        base_url: http://172.20.0.10:8989
        api_key: !env_var SONARR_API_KEY
        quality_definition:
          type: series
        # Recyclarr v8 removed the official include templates. Use guide-backed
        # quality profiles by TRaSH ID instead. This still syncs guide qualities,
        # score set, custom formats, and CF scores.
        # One "best available" profile: prefer 2160p, fall back to 1080p,
        # then 720p for older/rare shows. TRaSH's stock WEB-2160p profile is
        # 2160p-only, so we override its allowed qualities while keeping the
        # 2160p custom-format scoring.
        quality_profiles:
          - trash_id: d1498e7d189fbe6c7110ceaabb7473e6 # WEB-2160p
            name: WEB-2160p
            reset_unmatched_scores:
              enabled: true
            upgrade:
              allowed: true
              until_quality: WEB 2160p
              until_score: 10000
            min_format_score: 0
            quality_sort: top
            qualities:
              - name: WEB 2160p
                qualities:
                  - WEBDL-2160p
                  - WEBRip-2160p
              - name: WEB 1080p
                qualities:
                  - WEBDL-1080p
                  - WEBRip-1080p
              - name: Bluray-1080p
              - name: WEB 720p
                qualities:
                  - WEBDL-720p
                  - WEBRip-720p
              - name: Bluray-720p
        custom_formats:
          - trash_ids:
              - 3bc5f395426614e155e585a2f056cdf1 # Season Pack
            assign_scores_to:
              - name: WEB-2160p
                score: 5000

      sonarr-anime:
        base_url: http://172.20.0.11:8989
        api_key: !env_var SONARR_ANIME_API_KEY
        quality_definition:
          type: anime
        quality_profiles:
          - trash_id: 20e0fc959f1f1704bed501f23bdae76f # [Anime] Remux-1080p
            name: "[Anime] Remux-1080p"
        custom_formats:
          - trash_ids:
              - 3bc5f395426614e155e585a2f056cdf1 # Season Pack
            assign_scores_to:
              - name: "[Anime] Remux-1080p"
                score: 5000
          # Nothing in the name suggests English (no trusted group, no dual-audio or
          # multi-sub label). Single episodes fall below the minimum score; packs
          # stay possible as a last resort and arr-require-english checks the files.
          # shortcut: group list is a snapshot of the TRaSH anime/remux tiers,
          # refresh custom-formats/no-sign-of-english.json if good groups get hit.
          - trash_ids:
              - nixnas-no-sign-of-english
            assign_scores_to:
              - name: "[Anime] Remux-1080p"
                score: -2000
          # Optional English dub: a nudge of about one release-group tier.
          - trash_ids:
              - 418f50b10f1907201b6cfdf881f467b7 # Anime Dual Audio
            assign_scores_to:
              - name: "[Anime] Remux-1080p"
                score: 101

    radarr:
      radarr-main:
        base_url: http://172.20.0.12:7878
        api_key: !env_var RADARR_API_KEY
        quality_definition:
          type: movie
        # SQP-1 (2160p) is TRaSH's streaming-optimized 4K profile that
        # already includes 2160p first, then 1080p and 720p fallback.
        quality_profiles:
          - trash_id: 5128baeb2b081b72126bc8482b2a86a0 # [SQP] SQP-1 (2160p)
            name: "[SQP] SQP-1 (2160p)"
  '';

  ymlFile = pkgs.writeText "recyclarr.yml" recyclarrYml;

  # Our own custom formats, next to the TRaSH ones.
  settingsFile = pkgs.writeText "recyclarr-settings.yml" ''
    resource_providers:
      - name: nixnas-sonarr
        type: custom-formats
        path: /custom-formats
        service: sonarr
  '';
in
{
  virtualisation.oci-containers.containers.recyclarr = ml.onNet {
    image = config.nixnas.images.recyclarr;
    ip = "172.20.0.16";
    environment.TZ = cfg.timezone;
    environmentFiles =
      lib.optional hasSecret "/run/secrets/bootstrap_env"
      ++ [ "/run/recyclarr/env" ];
    extraOptions = [
      "--user=${toString cfg.mediaUid}:${toString cfg.mediaGid}"
    ];
    volumes = [
      "${cfg.appsDir}/recyclarr:/config"
      "${ymlFile}:/config/recyclarr.yml:ro"
      "${settingsFile}:/config/settings.yml:ro"
      "${./custom-formats}:/custom-formats:ro"
    ];
  };

  # The v9 server requires an API key for its own CLI. Nothing outside the
  # container uses it, so a fresh random key per boot is enough.
  systemd.services.recyclarr-env = {
    description = "Generate Recyclarr server API key";
    before = [ "docker-recyclarr.service" ];
    requiredBy = [ "docker-recyclarr.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -eu
      install -d -m 0700 /run/recyclarr
      umask 077
      [ -s /run/recyclarr/env ] || printf 'RECYCLARR_API_KEY=%s\n' \
        "$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')" > /run/recyclarr/env
    '';
  };
}
