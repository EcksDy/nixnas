# ================================================================
# NixNAS – Shared settings / constants
#
# Central place for values referenced across modules. Change your
# domain, IP, and media uid/gid here in ONE place.
# ================================================================
{ lib, ... }:
{
  options.nixnas = {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "8004228.xyz";
      description = "Base domain for reverse-proxy host rules (e.g. sonarr.\${domain}).";
    };

    lanSubnet = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "192.168.88.0/24";
      example = "192.168.1.0/24";
      description = ''
        LAN subnet to advertise via the Tailscale subnet router. Set null to
        skip subnet advertising (NAS still joins the tailnet, reachable by its
        own tailnet IP).
      '';
    };

    timezone = lib.mkOption {
      type = lib.types.str;
      default = "Asia/Tbilisi";
      description = "Timezone for the host and containers (TZ env).";
    };

    mediaUid = lib.mkOption {
      type = lib.types.int;
      default = 13000;
      description = "uid of the dedicated media service user.";
    };

    mediaGid = lib.mkOption {
      type = lib.types.int;
      default = 13000;
      description = "gid of the shared media group.";
    };

    appsDir = lib.mkOption {
      type = lib.types.str;
      default = "/apps/config";
      description = "Base dir for per-service container config/state (NVMe).";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/data";
      description = "Media data root (HDD). Single mount into containers for hardlinks.";
    };

    repoDir = lib.mkOption {
      type = lib.types.str;
      default = "/etc/nixos";
      description = ''
        Path to the checked-out config repo on the NAS. Used by the drift
        reporter to write state-snapshots/ where `git diff` can see them.
      '';
    };

    dockerNetwork = lib.mkOption {
      type = lib.types.str;
      default = "media-net";
      description = "Docker bridge network name for the media stack.";
    };

    dockerSubnet = lib.mkOption {
      type = lib.types.str;
      default = "172.20.0.0/24";
      description = "Subnet for the media-net docker network (static IPs).";
    };

    images = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      description = ''
        Pinned container image references (repo:tag). Pin to specific tags for
        reproducible rebuilds; bump deliberately. Update tags then rebuild.
      '';
      # Media images pull through the LAN image cache (host must match the
      # cache.<domain> router in modules/traefik.nix). Zot itself stays
      # direct so the cache engine can always bootstrap.
      default = {
        gluetun      = "cache.8004228.xyz/docker-images/qmcgaw/gluetun:v3.41.3";
        socketProxy  = "cache.8004228.xyz/lscr-images/linuxserver/socket-proxy:3.4.9-r0-ls109";
        qbittorrent  = "cache.8004228.xyz/lscr-images/linuxserver/qbittorrent:5.3.1_v2.1.3-ls491";
        sabnzbd      = "cache.8004228.xyz/lscr-images/linuxserver/sabnzbd:5.1.3-ls284";
        sonarr       = "cache.8004228.xyz/lscr-images/linuxserver/sonarr:4.0.20.3014-ls8";
        radarr       = "cache.8004228.xyz/lscr-images/linuxserver/radarr:7.0.3.10918-ls329";
        lidarr       = "cache.8004228.xyz/lscr-images/linuxserver/lidarr:3.1.0";
        prowlarr     = "cache.8004228.xyz/lscr-images/linuxserver/prowlarr:3.1.0.5799-ls171";
        bazarr       = "cache.8004228.xyz/lscr-images/linuxserver/bazarr:v1.6.2-ls375";
        flaresolverr = "cache.8004228.xyz/ghcr-images/flaresolverr/flaresolverr:v3.5.2";
        jellyfin     = "cache.8004228.xyz/lscr-images/linuxserver/jellyfin:12.4ubu2604-ls62";
        seerr        = "cache.8004228.xyz/ghcr-images/seerr-team/seerr:v3.5.2";
        recyclarr    = "cache.8004228.xyz/ghcr-images/recyclarr/recyclarr:9.0.0";
        zot          = "ghcr.io/project-zot/zot:v2.1.24";
      };
    };
  };
}
