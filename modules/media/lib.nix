# Shared helpers for media oci-containers.
# Usage: let ml = import ./lib.nix { inherit config lib pkgs; }; in ...
{ config, lib, pkgs }:
let
  cfg = config.nixnas;
  net = cfg.dockerNetwork;
  m = toString cfg.mediaUid;
  g = toString cfg.mediaGid;
in
rec {
  inherit net;
  puid = m;
  pgid = g;

  # Common env for LinuxServer.io (LSIO) images
  lsioEnv = {
    PUID = m;
    PGID = g;
    TZ = cfg.timezone;
    UMASK = "002";
  };

  # A container attached to media-net with a static IP + restart policy.
  # Args: { ip, extraOptions ? [], ... } merged into the oci-container def.
  onNet = { ip, extraOptions ? [ ], ... }@args:
    (builtins.removeAttrs args [ "ip" ]) // {
      extraOptions = [
        "--network=${net}"
        "--ip=${ip}"
      ] ++ extraOptions;
      autoStart = true;
    };

  # A container sharing a Gluetun network namespace (VPN sidecar).
  # No own IP; ports must be opened on the Gluetun container.
  viaGluetun = { via ? "gluetun", extraOptions ? [ ], ... }@args:
    (builtins.removeAttrs args [ "via" ]) // {
      dependsOn = (args.dependsOn or [ ]) ++ [ via ];
      extraOptions = [ "--network=container:${via}" ] ++ extraOptions;
      autoStart = true;
    };

  # ExecStartPost for a `docker run` unit: systemd marks it active before Docker
  # creates the container, so sidecars could not yet join its network namespace.
  waitForContainer = name: "${pkgs.writeShellScript "wait-for-${name}-container" ''
    for _ in $(${pkgs.coreutils}/bin/seq 1 300); do
      [ "$(${pkgs.docker}/bin/docker inspect --format '{{.State.Running}}' ${name} 2>/dev/null)" = true ] && exit 0
      ${pkgs.coreutils}/bin/sleep 0.1
    done
    echo '${name} container did not become ready within 30 seconds' >&2
    exit 1
  ''}";

  # Traefik labels for a service routed at <name>.<domain> on <port>.
  traefikLabels = { name, port }: {
    "traefik.enable" = "true";
    "traefik.docker.network" = net;
    "traefik.http.routers.${name}.rule" = "Host(`${name}.${cfg.domain}`)";
    "traefik.http.routers.${name}.entrypoints" = "websecure";
    "traefik.http.routers.${name}.tls" = "true";
    "traefik.http.routers.${name}.tls.certresolver" = "cloudflare";
    "traefik.http.services.${name}.loadbalancer.server.port" = toString port;
  };

  configVol = name: "${cfg.appsDir}/${name}:/config";
  dataVol = "${cfg.dataDir}:/data";

  # Per-service pinned API-key env file (rendered by modules/media/apikeys.nix).
  # Empty list when no secrets file exists yet (so config still evaluates/builds).
  apiKeyEnvFile = name:
    lib.optional (builtins.pathExists ../../secrets/arr.yaml)
      "/run/arr-apikeys/${name}.env";
}
