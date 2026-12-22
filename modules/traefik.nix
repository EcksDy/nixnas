# ================================================================
# Traefik – native reverse proxy, TLS via Cloudflare DNS-01
#
# - Docker provider via read-only socket-proxy (172.20.0.2:2375).
# - Wildcard *.${domain} cert through Cloudflare DNS-01.
# - File provider for VPN-side services (Prowlarr, qBit, SAB) that
#   live in gluetun's namespace and are reached via gluetun's IP.
#
# Secret: /run/secrets/cloudflare_env -> CF_DNS_API_TOKEN.
# ================================================================
{ config, lib, pkgs, ... }:
let
  cfg = config.nixnas;
  gluetunIP = "172.20.0.3";
  hasSecret = builtins.pathExists ../secrets/arr.yaml;

  # VPN-side services: routed to gluetun's internal IP/ports (not NAS host-published).
  dynamicConfig = {
    http = {
      routers = {
        prowlarr = {
          rule = "Host(`prowlarr.${cfg.domain}`)";
          entrypoints = [ "websecure" ];
          service = "prowlarr";
          tls.certresolver = "cloudflare";
        };
        qbittorrent = {
          rule = "Host(`torrent.${cfg.domain}`)";
          entrypoints = [ "websecure" ];
          service = "qbittorrent";
          tls.certresolver = "cloudflare";
        };
        sabnzbd = {
          rule = "Host(`usenet.${cfg.domain}`)";
          entrypoints = [ "websecure" ];
          service = "sabnzbd";
          tls.certresolver = "cloudflare";
        };
        # LAN container image cache (modules/image-cache.nix) — shelved; re-enable
        # with the flake.nix import.
        # imageCache = {
        #   rule = "Host(`cache.${cfg.domain}`)";
        #   entrypoints = [ "websecure" ];
        #   service = "imageCache";
        #   tls.certresolver = "cloudflare";
        # };
      };
      services = {
        prowlarr.loadbalancer.servers = [{ url = "http://${gluetunIP}:9696"; }];
        qbittorrent.loadbalancer.servers = [{ url = "http://${gluetunIP}:8081"; }];
        sabnzbd.loadbalancer.servers = [{ url = "http://${gluetunIP}:8080"; }];
        # imageCache.loadbalancer.servers = [{ url = "http://127.0.0.1:8080"; }];
      };
    };
  };
in
{
  services.traefik = {
    enable = true;
    # Use the official security release until Nixpkgs catches up.
    package = pkgs.stdenvNoCC.mkDerivation {
      pname = "traefik";
      version = "3.7.20";
      src = pkgs.fetchurl {
        url = "https://github.com/traefik/traefik/releases/download/v3.7.20/traefik_v3.7.20_linux_amd64.tar.gz";
        sha256 = "389736d8b121d4d41e044294df03ba4d8fe4ea3744e38ae270c10fbdaab8e10a";
      };
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      installPhase = ''
        install -Dm755 traefik $out/bin/traefik
      '';
      meta.mainProgram = "traefik";
    };

    staticConfigOptions = {
      entryPoints = {
        web = {
          address = ":80";
          http.redirections.entrypoint = {
            to = "websecure";
            scheme = "https";
          };
        };
        websecure = {
          address = ":443";
          # Request ONE wildcard cert for the whole domain so every subdomain
          # (sonarr., torrent., usenet., ...) is covered without a per-host
          # DNS-01 challenge.
          http.tls = {
            certResolver = "cloudflare";
            domains = [{
              main = cfg.domain;
              sans = [ "*.${cfg.domain}" ];
            }];
          };
        };
      };

      providers.docker = {
        endpoint = "tcp://172.20.0.2:2375";
        exposedByDefault = false;
        network = cfg.dockerNetwork;
      };

      certificatesResolvers.cloudflare.acme = {
        email = "admin@${cfg.domain}";
        storage = "/var/lib/traefik/acme.json";
        dnsChallenge = {
          provider = "cloudflare";
          # Check propagation against the domain's authoritative NS (Cloudflare)
          # rather than public recursors, which lag and cause
          # "did not return the expected TXT record / time limit exceeded".
          resolvers = [ "1.1.1.1:53" "8.8.8.8:53" ];
          # Give Cloudflare a moment to publish the TXT before verifying.
          delayBeforeCheck = "20";
        };
      };

      # api.dashboard could be enabled + routed later if desired.
    };

    dynamicConfigOptions = dynamicConfig;
  };

  # Cloudflare token for DNS-01 (CF_DNS_API_TOKEN) via sops env file, and
  # ordering after the media network exists.
  systemd.services.traefik = {
    after = [ "init-${cfg.dockerNetwork}.service" ];
    wants = [ "init-${cfg.dockerNetwork}.service" ];
    serviceConfig.EnvironmentFile = lib.optionals hasSecret [ "/run/secrets/cloudflare_env" ];
    # Skip lego's own DNS propagation pre-check (public recursors lag and cause
    # "did not return the expected TXT record / time limit exceeded"). Let the
    # ACME CA do the authoritative verification instead.
    environment.CF_PROPAGATION_DISABLE_CHECKS = "true";
  };
}
