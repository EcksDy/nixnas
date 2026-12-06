# ================================================================
# Gluetun (search) – second ProtonVPN exit for public indexer traffic.
#
# Prowlarr sends public indexers through this exit (HTTP proxy :8888 and
# flaresolverr-search :8191, wired by arr-bootstrap via the `searchvpn` tag).
# Torrents and private trackers keep the stable exit in ./gluetun.nix.
#
# search-vpn-rotate.timer moves this exit to another server when a routed
# indexer starts failing (blocks/rate limits), at most every 30 minutes.
#
# Secret: /run/secrets/gluetun_search_env with WIREGUARD_PRIVATE_KEY (and
# WIREGUARD_ADDRESSES) from a second Proton WireGuard config.
# ================================================================
{ config, lib, pkgs, ... }:
let
  ml = import ./lib.nix { inherit config lib pkgs; };
  cfg = config.nixnas;
  hasSecret = builtins.pathExists ../../secrets/arr.yaml;
  controlEnv = "/run/gluetun-search/control.env";
  rotate = pkgs.writeShellApplication {
    name = "search-vpn-rotate";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnused ];
    text = builtins.readFile ../../scripts/search-vpn-rotate.sh;
  };
in
lib.mkIf hasSecret {
  virtualisation.oci-containers.containers = {
    gluetun-search = ml.onNet {
      image = cfg.images.gluetun;
      ip = "172.20.0.17";
      environment = {
        TZ = cfg.timezone;
        VPN_SERVICE_PROVIDER = "protonvpn";
        VPN_TYPE = "wireguard";
        # A broad server pool, so each rotation is likely to land on a new IP.
        SERVER_COUNTRIES = lib.concatStringsSep "," [
          # Nearest to the NAS (25-43 ms measured from home), then the wider pool.
          "Georgia" "Bulgaria" "Romania" "Azerbaijan" "Greece" "Serbia" "Moldova"
          "Austria" "Switzerland" "Netherlands" "Denmark" "Sweden" "Germany" "Norway" "Iceland"
        ];
        HTTPPROXY = "on";
        # Prowlarr uses the proxy (8888) and FlareSolverr (8191); the rotation
        # timer uses the API-key protected control server (8000).
        FIREWALL_INPUT_PORTS = "8000,8191,8888";
      };
      environmentFiles = [ "/run/secrets/gluetun_search_env" controlEnv ];
      extraOptions = [
        "--cap-add=NET_ADMIN"
        "--device=/dev/net/tun:/dev/net/tun"
      ];
    };

    # Cloudflare cookies are tied to the solving IP, so public indexers need a
    # FlareSolverr on the same exit as their proxied requests.
    flaresolverr-search = ml.viaGluetun {
      via = "gluetun-search";
      image = cfg.images.flaresolverr;
      environment = {
        TZ = cfg.timezone;
        LOG_LEVEL = "info";
      };
    };
  };

  systemd.services."docker-gluetun-search".serviceConfig.ExecStartPost =
    lib.mkAfter [ (ml.waitForContainer "gluetun-search") ];

  systemd.services."docker-flaresolverr-search" = {
    after = [ "docker-gluetun-search.service" ];
    requires = [ "docker-gluetun-search.service" ];
    partOf = [ "docker-gluetun-search.service" ];
  };

  # Control-server API key, fresh per boot; only the rotation timer uses it.
  systemd.services.gluetun-search-control-env = {
    description = "Generate gluetun-search control server API key";
    before = [ "docker-gluetun-search.service" ];
    requiredBy = [ "docker-gluetun-search.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -eu
      install -d -m 0700 /run/gluetun-search
      umask 077
      [ -s ${controlEnv} ] || printf 'HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE={"auth":"apikey","apikey":"%s"}\n' \
        "$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')" > ${controlEnv}
    '';
  };

  systemd.services.search-vpn-rotate = {
    description = "Rotate the search VPN exit when routed indexers fail";
    after = [ "docker-gluetun-search.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${rotate}/bin/search-vpn-rotate";
      StateDirectory = "search-vpn-rotate";
    };
  };

  systemd.timers.search-vpn-rotate = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "5min";
    };
  };
}
