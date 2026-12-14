# ================================================================
# Image cache – pull-through container registry cache for the LAN
#
# Topology (planning/image-cache-plan.md):
#   clients → Traefik :443 (cache.${domain}) → nginx 127.0.0.1:8080
#             ├── /v2/  → Zot 127.0.0.1:5000 (pass-through, pushes blocked)
#             └── phase 2 (dnf/rpm): proxy_cache locations, 50 GiB budget
#
# - Zot (pinned; sync extension) pull-through caches docker.io, ghcr.io,
#   lcr.io, registry.k8s.io and quay.io into /apps/image-cache (NVMe),
#   one namespace dir per upstream.
# - D7 caps: ext4 project quotas per namespace dir (20/20/16/12/12 GiB).
#   The quota unit runs before docker.service so dirs carry project flags
#   before Zot writes. prjquota is mount-time-only (the kernel refuses to
#   enable it on a live remount): fstab carries it via disko, but an
#   already-installed /apps needs `tune2fs -O project` + a fresh mount;
#   until then the unit degrades to uncapped instead of failing.
# - D10: nginx blocks every write verb on /v2/ — pulls only, no poisoning.
#   Zot stays loopback-only; nginx is the single entrypoint.
# ================================================================
{ config, lib, pkgs, ... }:
let
  cfg = config.nixnas;

  # One namespace per upstream registry (D7): dir name, cap in GiB,
  # project quota id, upstream URL.
  namespaces = [
    { name = "docker-images"; gib = 20; id = 88001; url = "https://registry-1.docker.io"; }
    { name = "ghcr-images";   gib = 20; id = 88002; url = "https://ghcr.io"; }
    { name = "lscr-images";   gib = 16; id = 88003; url = "https://lscr.io"; }
    { name = "k8s-images";    gib = 12; id = 88004; url = "https://registry.k8s.io"; }
    { name = "quay-images";   gib = 12; id = 88005; url = "https://quay.io"; }
  ];

  syncRegistries = map (ns: {
    urls = [ ns.url ];
    content = [ { prefix = "**"; destination = "/${ns.name}"; } ];
    onDemand = true;
    tlsVerify = true;
    # 0s (default) would check the upstream on every request → rate limits.
    manifestCheckInterval = "15m";
  }) namespaces;

  quotaScript = lib.concatMapStringsSep "\n" (ns: ''
    ${pkgs.e2fsprogs}/bin/chattr -p ${toString ns.id} +P /apps/image-cache/${ns.name}
    ${pkgs.quota}/bin/setquota -P ${toString ns.id} 0 ${toString ns.gib}G 0 0 /apps
  '') namespaces;

  zotConfig = builtins.toJSON {
    distSpecVersion = "1.1.1";
    storage = {
      rootDirectory = "/var/lib/zot";
      # Sanity wall per repo (D7); real caps are the project quotas above.
      maxRepoBytes = 3221225472; # 3 GiB
      gc = true;
      gcInterval = "6h";
      gcTimeWindow = "02:00-05:00";
      gcDelay = "2h";
      # Pull-based retention (~30d) + untagged pruning. Schema per
      # zot v2.1.24 examples/config-retention.json.
      retention = {
        dryRun = false;
        delay = "24h";
        policies = [ {
          repositories = [ "**" ];
          deleteReferrers = true;
          deleteUntagged = true;
          keepTags = [ {
            mostRecentlyPushedCount = 10;
            mostRecentlyPulledCount = 10;
            pulledWithin = "720h";
            pushedWithin = "720h";
          } ];
          keepUntagged = {
            pulledWithin = "720h";
            pushedWithin = "720h";
          };
        } ];
      };
    };
    http = {
      # Inside the container; the host publish is loopback-only.
      address = "0.0.0.0";
      port = "5000";
      # docker.io serves Docker schema-2 manifests.
      compat = [ "docker2s2" ];
    };
    extensions.sync = {
      enable = true;
      registries = syncRegistries;
    };
  };
in
{
  # --- Zot pull-through cache (loopback-only) ---
  virtualisation.oci-containers.containers.zot = {
    image = cfg.images.zot;
    environment.TZ = cfg.timezone;
    volumes = [
      "/apps/image-cache:/var/lib/zot"
      "/etc/zot/config.json:/etc/zot/config.json:ro"
    ];
    extraOptions = [ "--publish=127.0.0.1:5000:5000" ];
  };

  environment.etc."zot/config.json".text = zotConfig;

  # --- Cache edge: /v2/ pass-through + push lockdown (D10) ---
  services.nginx = {
    enable = true;
    eventsConfig = ''
      worker_connections 1024;
    '';
    virtualHosts."image-cache" = {
      listen = [ { addr = "127.0.0.1"; port = 8080; } ];
      locations."/v2/" = {
        proxyPass = "http://127.0.0.1:5000";
        extraConfig = ''
          proxy_buffering off;
          proxy_request_buffering off;
          client_max_body_size 0;
          proxy_read_timeout 600s;
          # Pulls only: block blob-upload/manifest-push/delete (verified D10).
          limit_except GET HEAD { deny all; }
        '';
      };
    };
  };

  # --- D7 caps: project quotas on the namespace dirs ---
  systemd.services.image-cache-quota = {
    description = "Image-cache namespace dirs + ext4 project quotas";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    # Dirs must carry project flags before Zot (via docker) writes.
    before = [ "docker.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      if ! ${pkgs.util-linux}/bin/mountpoint -q /apps; then
        echo "image-cache-quota: /apps not mounted" >&2
        exit 1
      fi
      # prjquota is mount-time-only: the kernel refuses to enable it on a
      # live remount. When absent, run uncapped (pulls keep working,
      # maxRepoBytes still limits per-repo growth) and print the one-shot
      # enablement recipe; exit 0 so nixos-rebuild switch never fails here.
      if ! ${pkgs.gnugrep}/bin/grep ' /apps ' /proc/mounts | ${pkgs.gnugrep}/bin/grep -q prjquota; then
        echo "image-cache-quota: prjquota NOT enabled on /apps - size caps not enforced" >&2
        echo "  one-shot enablement (all containers down ~1 min, docker root is /apps/docker):" >&2
        echo "    sudo tune2fs -O project /dev/nvme0n1p3" >&2
        echo "    sudo systemctl stop docker; sudo umount /apps; sudo mount /apps; sudo systemctl start docker" >&2
        echo "    sudo systemctl restart image-cache-quota" >&2
        mkdir -p /apps/image-cache
        exit 0
      fi
      mkdir -p /apps/image-cache
    '' + quotaScript;
  };

  systemd.tmpfiles.rules = [
    "d /apps/image-cache 0755 root root -"
  ];
}
