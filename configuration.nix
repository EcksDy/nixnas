{ config, pkgs, lib, ... }:

let
  ugreenctl = pkgs.stdenvNoCC.mkDerivation {
    pname = "ugreenctl";
    version = "0.2.0";

    src = pkgs.fetchurl {
      url = "https://github.com/BearHero520/UGREEN-NAS-Hardware/releases/download/v0.2.0/ugreenctl-v0.2.0-linux-x86_64.tar.gz";
      hash = "sha256-or1VKDCKuwlvd6A+PiLfK0wJvTnQsY3d6ms4jPFDzXM=";
    };

    sourceRoot = "ugreenctl-v0.2.0-linux-x86_64";
    nativeBuildInputs = [ pkgs.autoPatchelfHook pkgs.makeWrapper ];
    buildInputs = [ pkgs.stdenv.cc.cc.lib ];

    installPhase = ''
      install -Dm755 bin/ugreenctl $out/libexec/ugreenctl
      mkdir -p $out/lib/ugreenctl
      cp -r lib/ugreenctl/models $out/lib/ugreenctl/
      makeWrapper $out/libexec/ugreenctl $out/bin/ugreenctl \
        --add-flags "--plugin-dir $out/lib/ugreenctl/models"
    '';
  };
in
{
  # ============================================================
  # Boot
  # ============================================================
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.kernelPackages = pkgs.linuxPackages_6_18;


  # ============================================================
  # Nix Settings
  # ============================================================
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  # ============================================================
  # Locale
  # ============================================================
  time.timeZone = config.nixnas.timezone;
  i18n.defaultLocale = "en_US.UTF-8";
  console.keyMap = "de";

  # ============================================================
  # Network
  # ============================================================
  networking = {
    hostName = "nixnas";
    # Static LAN address used by Cloudflare public DNS records (wildcard A) and the
    # Tailscale subnet route. If the active NIC changes, update enp3s0 below.
    useDHCP = false;
    interfaces.enp3s0.ipv4.addresses = [{
      address = "192.168.88.9";
      prefixLength = 24;
    }];
    defaultGateway = "192.168.88.1";
    nameservers = [ "1.1.1.1" "9.9.9.9" ];
    firewall = {
      enable = true;
      allowedTCPPorts = [
        22    # SSH
        80    # Traefik HTTP (LAN)
        443   # Traefik HTTPS (LAN)
      ];
      # NFS removed. Tailscale UDP port + trusted iface handled in modules/tailscale.nix.
    };
  };

  # ============================================================
  # Users & Groups
  # ============================================================
  users.users.admin = {
    isNormalUser = true;
    extraGroups = [ "wheel" "networkmanager" "docker" "media" ];
    initialPassword = "changeme";
    # ⚠️ Change after first login: passwd
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINRnyrWuIqd1EJ9xGQjura9BlNggYCB2iSYXioTPQwBG pi@nixnas-20260720"
    ];
  };

  # Dedicated non-login media service user/group (uid/gid 13000).
  # All arr containers run as this identity; owns the /data media tree.
  users.groups.media.gid = config.nixnas.mediaGid;
  users.users.media = {
    isSystemUser = true;
    uid = config.nixnas.mediaUid;
    group = "media";
    description = "Media stack service user";
  };

  # Remember sudo authentication for 3 hours (sudo uses minutes here).
  security.sudo.extraConfig = ''
    Defaults timestamp_timeout=180
  '';

  # ============================================================
  # SSH
  # ============================================================
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = true;
      KbdInteractiveAuthentication = true;
      ClientAliveInterval = 60;
      ClientAliveCountMax = 5;
    };
  };

  # ============================================================
  # Terminal Environment
  # ============================================================
  environment.variables.TERM = "xterm-256color";

  # ============================================================
  # HDD Spindown & Acoustic Management
  # ============================================================
  systemd.services.hdd-power-management = {
    description = "Set HDD spindown timer and acoustic management";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-udev-settle.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      # Spindown after 20 minutes idle (value 240 = 20min * 5s units)
      ${pkgs.hdparm}/bin/hdparm -S 240 /dev/sda || true
      # Acoustic Management: 128 = quiet mode
      ${pkgs.hdparm}/bin/hdparm -M 128 /dev/sda || true
    '';
  };

  # ============================================================
  # Fail2Ban – SSH brute-force protection
  # ============================================================
  services.fail2ban = {
    enable = true;
    ignoreIP = [
      "127.0.0.1/8"
      "192.168.88.0/24"
    ];
    maxretry = 10;
    bantime = "10m";
    bantime-increment = {
      enable = true;
      maxtime = "48h";
    };
    jails.sshd = {
      settings = {
        enabled = true;
        port = "ssh";
        filter = "sshd";
        maxretry = 10;
        findtime = "10m";
        bantime = "10m";
      };
    };
  };

  # ============================================================
  # Packages
  # ============================================================
  environment.systemPackages = with pkgs; [
    # Editors
    nano
    vim

    # System info & monitoring
    htop
    btop
    iotop
    fastfetch
    lsof
    pciutils       # lspci
    usbutils       # lsusb
    dmidecode      # hardware info
    lm_sensors
    ugreenctl      # UGREEN AC power-recovery controller

    # Disk tools
    smartmontools  # smartctl
    hdparm
    btrfs-progs
    parted
    gptfdisk       # gdisk, sgdisk
    nvme-cli       # nvme smart-log, etc.
    ncdu           # disk usage

    # Network tools
    ethtool        # NIC info
    iperf3         # bandwidth test
    dnsutils       # dig, nslookup

    # General utilities
    git
    tmux
    rsync
    wget
    curl
    tree
    file
    unzip
    jq
    ffmpeg         # ffprobe/ffmpeg media inspection tools
    bc
    efibootmgr

    # Docker management
    docker-compose

    # Dashboard tool
    (writeShellScriptBin "nixnas-status" (builtins.readFile ./scripts/nixnas-status))
  ];

  # Reconcile before it87 claims the controller; during a live switch defer
  # cleanly until reboot rather than unloading the active fan driver.
  systemd.services.ugreen-ac-recovery = {
    description = "Set UGREEN AC power recovery to always on";
    wantedBy = [ "systemd-modules-load.service" ];
    before = [ "systemd-modules-load.service" ];
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = [ ugreenctl ];
    script = ''
      if [ -d /sys/module/it87 ]; then
        echo "it87 already active; deferring AC recovery reconciliation until reboot"
        exit 0
      fi

      current=$(ugreenctl power startup get)
      if [ "$current" != "on" ]; then
        ugreenctl --apply power startup set on
      fi
      current=$(ugreenctl power startup get)
      test "$current" = "on"
      echo "AC recovery policy: $current"
    '';
  };

  # ============================================================
  # Docker
  # ============================================================
  virtualisation.docker = {
    enable = true;
    # Docker 29.10.1 security release, pinned as in Nixpkgs master until the
    # stable channel ships it.
    package = pkgs.docker.override {
      version = "29.10.1";
      cliRev = "v29.10.1";
      cliHash = "sha256-bTOrXDoN+wGCIsPyglxQby9Ix7E7HW+/tzo1MRLvjxE=";
      mobyRev = "docker-v29.10.1";
      mobyHash = "sha256-Eww36dviOrGxWTY4t66eEvGc4bONzr3Y/o22lKI6yhU=";
      runcRev = "v1.5.3";
      runcHash = "sha256-4BbLZtIjX1UXDHTbi5dH9MhtGmGDVTzMztOiIZolrZk=";
      containerdRev = "v2.4.2";
      containerdHash = "sha256-RP1qn/dlfVCAwe3ZxASStzGZmuYwdUVwfPGG8XByNNk=";
    };
    # Store Docker data on NVMe /apps partition
    daemon.settings = {
      data-root = "/apps/docker";
    };
  };
  # oci-containers use the docker backend (Q12 decision).
  virtualisation.oci-containers.backend = "docker";

  # ============================================================
  # SMART Monitoring
  # ============================================================
  services.smartd = {
    enable = true;
    autodetect = true;
    notifications.mail.enable = false;
    # Short self-test daily 04:00, long self-test Sunday 02:00
    # Temperature warning at 45°C, critical at 55°C
    defaults.monitored = "-a -o on -S on -n standby,q -s (S/../.././04|L/../../7/02) -W 4,45,55";
  };

  # ============================================================
  # btrfs Scrub – monthly data integrity check
  # ============================================================
  services.btrfs.autoScrub = {
    enable = true;
    interval = "monthly";
    fileSystems = [ "/data" ];
  };

  # ============================================================
  # Directory Structure
  #
  # /apps (NVMe): docker data-root + per-service config/state.
  # /data (HDD):  TRaSH Guides layout. torrents/usenet/media in ONE
  #               filesystem (plain dirs, NOT subvolumes) so hardlinks
  #               + instant atomic-move imports work. Owned media:media,
  #               mode 2775 (setgid) so new files inherit the group.
  # ============================================================
  systemd.tmpfiles.rules =
    let
      m = "${toString config.nixnas.mediaUid}";
      g = "${toString config.nixnas.mediaGid}";
      dataDir = config.nixnas.dataDir;
      appsBase = config.nixnas.appsDir;
      # setgid dir owned by media:media
      mediaDir = p: "d ${p} 2775 ${m} ${g} -";
    in
    [
      # --- /apps (NVMe) ---
      "d /apps/docker    0710 root  root -"
      "d ${appsBase}     0755 root  root -"
    ]
    ++ [
      # --- /data (HDD) TRaSH tree ---
      (mediaDir "${dataDir}/torrents")
      (mediaDir "${dataDir}/torrents/incomplete")
      (mediaDir "${dataDir}/torrents/incomplete/tv")
      (mediaDir "${dataDir}/torrents/incomplete/movies")
      (mediaDir "${dataDir}/torrents/incomplete/music")
      (mediaDir "${dataDir}/torrents/incomplete/anime")
      (mediaDir "${dataDir}/torrents/tv")
      (mediaDir "${dataDir}/torrents/movies")
      (mediaDir "${dataDir}/torrents/music")
      (mediaDir "${dataDir}/torrents/anime")

      (mediaDir "${dataDir}/usenet")
      (mediaDir "${dataDir}/usenet/incomplete")
      (mediaDir "${dataDir}/usenet/tv")
      (mediaDir "${dataDir}/usenet/movies")
      (mediaDir "${dataDir}/usenet/music")
      (mediaDir "${dataDir}/usenet/anime")

      (mediaDir "${dataDir}/media")
      (mediaDir "${dataDir}/media/tv")
      (mediaDir "${dataDir}/media/movies")
      (mediaDir "${dataDir}/media/music")
      (mediaDir "${dataDir}/media/anime")
    ];

  # ============================================================
  # State Version – do NOT change after install!
  # ============================================================
  system.stateVersion = "26.05";
}
