{
  config,
  inputs,
  lib,
  pkgs,
  namespace,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.hosts.capstan;
  sops = config.sops;
  lmdbCompact = pkgs.callPackage ../../../../packages/lmdb-compact { };
  # Cross-compile ONLY the kernel (aarch64-linux -> x86_64-linux, zero FEX)
  # when building capstan from an ARM host with CROSS_X86_KERNEL=true --impure.
  # Every userspace package stays untouched x86_64-linux.
  crossX86Kernel = builtins.getEnv "CROSS_X86_KERNEL" == "true";
  kernelPkgs =
    if crossX86Kernel then
      import inputs.nixpkgs {
        system = "aarch64-linux";
        crossSystem = "x86_64-linux";
        config.allowUnfree = true;
      }
    else
      pkgs;
  kernelBuildPkgs = kernelPkgs.buildPackages;

  nvmeDebugCollector = pkgs.writeShellApplication {
    name = "nvme-debug-collector";

    runtimeInputs = with pkgs; [
      coreutils
      gawk
      nvme-cli
      util-linux
    ];

    text = ''
      #!/bin/bash
      set -euo pipefail

      echo "Enabling NVMe dynamic debug..."
      echo "file drivers/nvme/host/* +p" > /sys/kernel/debug/dynamic_debug/control || true

      echo "Enabling NVMe trace events..."
      for ev in nvme_complete_rq nvme_timeout nvme_setup_cmd nvme_sq; do
        if [ -e "/sys/kernel/debug/tracing/events/nvme/$ev/enable" ]; then
          echo 1 > "/sys/kernel/debug/tracing/events/nvme/$ev/enable"
        fi
      done

      echo "Setting ftrace timestamp mode..."
      # echo 1 > /sys/kernel/debug/tracing/options/print-timestamp
      echo nop > /sys/kernel/debug/tracing/current_tracer
      echo > /sys/kernel/debug/tracing/trace

      echo "Starting trace + dmesg streaming to journal..."
      stdbuf -oL awk "{ print strftime(\"[%Y-%m-%d %H:%M:%S]\"), \$0 }" /sys/kernel/debug/tracing/trace_pipe &
      stdbuf -oL awk "{ print strftime(\"[%Y-%m-%d %H:%M:%S]\"), \$0 }" < <(dmesg -wH) &

      echo "Starting SMART log polling..."
      while :; do
        echo "===== SMART log $(date) ====="
        nvme smart-log /dev/nvme1n1 || echo "SMART read failed"
        sleep 30
      done
    '';
  };
in
{
  options.${namespace}.hosts.capstan = {
    enable = mkBoolOpt false "Whether to enable base capstan server configuration";
    allFeatures = mkBoolOpt true "Whether to enable all features. Set to false for safe boot mode with minimal services.";
    # hostname = mkOpt types.str "" "Hostname for the server";
    ipAddress = mkOpt types.str "" "Main Static management IP address with CIDR";
    bonding = {
      mode = mkOpt (types.enum [
        "none"
        "standard"
        "mellanox"
      ]) "none" "Type of bonding to configure. 'none' disables bonding.";

      members = mkOpt (types.listOf types.str) [ ] {
        description = "List of permanent MAC addresses of the interfaces to include in the bond.";
        example = ''[ "00:1A:2B:3C:4D:5E" "00:1A:2B:3C:4D:5F" ]'';
      };
      ipAddress =
        mkOpt types.str ""
          "Static IP address with CIDR for the bond interface (e.g., \"10.0.0.5/24\").";

      mellanoxPcieAddress =
        mkOpt types.str ""
          "PCIe address of the Mellanox card. Required only if mode is 'mellanox'.";
    };
    interfaceMac = mkOpt types.str "" "Static IP Interface mac address";
    gateway = mkOpt types.str "" "Default gateway";
    bcachefsInitDevice = mkOpt types.str "" "Device path for one of the bcachefs pool drives";
    mountpoint = mkOpt types.str "/mnt/pool" "Path to mount bcachefs pool";
    nvidiaSupport = mkBoolOpt false "Whether to enable nvidia GPU support";
    isFirstK8sNode = mkBoolOpt false "Whether node is the first in the cluster";
    k8sNodeIp = mkOpt types.str "" "IP address for custom k8s node IP";
    k8sNodeIface = mkOpt types.str "" "Iface for k8s";
    k8sServerAddr =
      mkOpt types.str ""
        "Address of the server node to connect to (not needed for the first node).";
    # k3s data-dir: control plane (server/ — etcd WAL + TLS) lives on fast
    # local ext4 (/var/lib/rancher/k3s on nvme0), NOT the shared bcachefs
    # pool, so etcd fsync never competes with garage/JuiceFS/containerd IO.
    # agent/ (92G image cache) stays on the pool via k3sAgentSymlink below.
    k3sDataDir = mkOpt types.path "/var/lib/rancher/k3s" "Directory to use for k3s data.";
    bondMembers =
      mkOpt (types.listOf types.str) [ ]
        "List of network interfaces to include in the bond";
    cominPollerRandomDelay = mkOpt types.int 28800 "Random delay for comin poller in seconds.";
  };

  config = mkIf cfg.enable {
    # Assertion to ensure Mellanox PCIe address is set when needed
    assertions = [
      {
        assertion = cfg.bonding.mode != "mellanox" || cfg.bonding.mellanoxPcieAddress != "";
        message = "When bonding mode is 'mellanox', `bonding.mellanoxPcieAddress` must be set.";
      }
    ];
    # GTX 1080/1080 Ti support uses the proprietary NVIDIA kernel module;
    # the open kernel module does not support Pascal GPUs.
    #
    # 595.71.05 (nixpkgs 26.05 "stable") cannot build against Linux 7.2,
    # which removed strncpy() from include/linux/string.h; nixpkgs#554125
    # is still open, so pin the fixed 595.99.02 release from the upstream
    # workaround in NixOS/nixpkgs#554125 / discourse topic 79845.
    # Drop this override once nvidiaPackages.stable >= 595.99.02.
    hardware.nvidia = mkIf cfg.nvidiaSupport (
      let
        nvidiaArgs = {
          version = "595.99.02";
          sha256_64bit = "sha256-6HR3lYv3YwcFSTJL1a1slI66btIQ5EAFs+/4SUD24ew=";
          sha256_aarch64 = "sha256-CCqHZTN2KNOZ4yZp2rDcuRJp9pHfRw47k4m4dWnS/2w=";
          openSha256 = "sha256-T36x/jx8yQ8l3LFp1rZIrTfcSwbGy8YSAvXOUSptpb4=";
          settingsSha256 = "sha256-GYCcnxfKPrTCrsmd25sMyzfC5cqJQJx0c31haooyTYM=";
          persistencedSha256 = "sha256-VyKtF/HdHPQrHHK6opSO69M72LmnGZtauuchj9uuje8=";
        };
        nativeNvidia = pkgs.linuxPackages_latest.nvidiaPackages.mkDriver nvidiaArgs;
        crossNvidia = config.boot.kernelPackages.nvidiaPackages.mkDriver nvidiaArgs;
      in
      {
        open = false;
        modesetting.enable = true;
        # When CROSS_X86_KERNEL=true, keep all NVIDIA userspace (nvidia-x11,
        # lib32, nvidia-settings) on pure x86_64-linux (no duplicate cross glibc
        # or broken cross nvidia-settings) while swapping ONLY the kernel module
        # (.mod/.open) to the cross-compiled module built against crossKernel.
        package =
          if crossX86Kernel then
            nativeNvidia.overrideAttrs (old: {
              passthru = (old.passthru or { }) // {
                inherit (crossNvidia) mod open;
              };
            })
          else
            crossNvidia;
      }
    );
    services.xserver.videoDrivers = mkIf cfg.nvidiaSupport [ "nvidia" ];
    boot.blacklistedKernelModules = mkIf cfg.nvidiaSupport [ "nouveau" ];

    # enable custom secrets
    sops.secrets = mkMerge [
      {
        k8s_token = {
          sopsFile = ./secrets.enc.yaml;
        };
      }
    ];

    # enable GPU drivers
    hardware.enableRedistributableFirmware = true;
    hardware.firmware = [ pkgs.linux-firmware ];
    # boot.kernel.sysctl = {
    #   "kernel.sysrq" = 1;
    # };
    # # Enable the console
    # console = {
    #   enable = true;
    #   keyMap = "us"; # Or your preferred keymap
    # };
    # advanced bcachefs support
    boot.kernelParams = [
      # disable Active State Power Management for motherboards (b450F would put CPU power too low on idle and crash system)
      "pcie_aspm=off"
      "pcie_port_pm=off"
      # disable nvme sleep states
      "nvme_core.default_ps_max_latency_us=0"
    ]
    ++ optionals cfg.nvidiaSupport [
      "nouveau.modeset=0"
      "nvidia-drm.modeset=1"
      "nvidia-drm.fbdev=1"
    ];
    boot.supportedFilesystems = [ "bcachefs" ];
    boot.kernelModules = [
      "bcachefs"
    ];
    # use latest kernel - required by bcachefs
    # Route CC through ccache with the shared /var/cache/ccache dir so
    # interrupted or patched custom kernel rebuilds reuse compiled objects
    # (mirrors nixos-on-arm's ccache-cc shim). When CROSS_X86_KERNEL=true
    # (--impure), swap ONLY the kernel derivation to aarch64->x86_64 cross so
    # the kernel compiles natively on ARM with zero FEX emulation while
    # kernelPackages userspace (nvidia-x11, 32-bit libs, etc.) stays x86_64.
    boot.kernelPackages = pkgs.linuxPackages_latest.extend (_final: prev: {
      kernel =
        (if crossX86Kernel then kernelPkgs.linuxPackages_latest.kernel else prev.kernel).overrideAttrs
          (old: let
        ccEntry = lib.findFirst (f: lib.hasPrefix "CC=" f)
          "CC=${kernelBuildPkgs.stdenv.cc}/bin/${kernelBuildPkgs.stdenv.cc.targetPrefix}gcc"
          (old.makeFlags or [ ]);
        realCc = lib.removePrefix "CC=" ccEntry;
        ccacheCc = kernelBuildPkgs.writeShellScript "ccache-cc" ''
          for a in "$@"; do
            case "$a" in
              *-Wa,--version*) exec ${realCc} "$@" ;;
            esac
          done
          exec ${kernelBuildPkgs.ccache}/bin/ccache ${realCc} "$@"
        '';
      in {
        nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ kernelBuildPkgs.ccache ];
        makeFlags = map (f:
          if lib.hasPrefix "CC=" f then "CC=${ccacheCc}" else f
        ) (old.makeFlags or [ ]);
        preConfigure = (old.preConfigure or "") + ''
          export CCACHE_DIR=/var/cache/ccache
          export CCACHE_TEMPDIR="$TMPDIR"
          export CCACHE_UMASK=000
          export CCACHE_NOHASHDIR=1
          export CCACHE_COMPILERCHECK=content
          if ! mkdir -p "$CCACHE_DIR" 2>/dev/null || [ ! -w "$CCACHE_DIR" ]; then
            export CCACHE_DIR="$PWD/.ccache"
            mkdir -p "$CCACHE_DIR"
          fi
        '';
      });
    } // lib.optionalAttrs crossX86Kernel {
      # bcachefs-tools-1.39.7 codegen only passes --target to clang in userspace
      # mode; Kbuild mode passes flags verbatim after `--`, so clang defaulted
      # to the build host triple (aarch64) instead of x86_64.
      bcachefs = prev.bcachefs.overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          substituteInPlace src/fs/bcachefs/Makefile \
            --replace-fail "-- \$(bcachefs-codegen-cflags)" \
                           "-- --target=x86_64-unknown-linux-gnu \$(bcachefs-codegen-cflags)"
        '';
      });
    });

    # Ensure NixOS's bcachefs module uses our patched kernelPackages.bcachefs
    # when cross-compiling (default calls cfg.package.kernelModule directly).
    boot.bcachefs.modulePackage = lib.mkIf crossX86Kernel config.boot.kernelPackages.bcachefs;

    nix.settings.extra-sandbox-paths = [
      "/var/cache/ccache"
    ];

    # Tailscale ProxyGroup ingress requires the legacy IPv4 iptables mangle
    # table. Linux 7.2's default kernel configuration omits these modules,
    # so enable them in the same kernel build rather than changing the kernel
    # version or relying on boot.kernelModules alone.
    boot.kernelPatches = [
      {
        name = "legacy-iptables-for-tailscale-proxy";
        patch = null;
        structuredExtraConfig = with lib.kernel; {
          # Linux 7.2 gates all iptables-legacy tables behind this bool.
          NETFILTER_XTABLES_LEGACY = yes;
          IP_NF_IPTABLES_LEGACY = module;
          IP_NF_IPTABLES = module;
          IP_NF_FILTER = module;
          IP_NF_NAT = module;
          IP_NF_MANGLE = module;
          IP_NF_TARGET_MASQUERADE = module;
          NETFILTER_XT_TARGET_MARK = module;
          NETFILTER_XT_TARGET_CONNMARK = module;
          NETFILTER_XT_TARGET_MASQUERADE = module;
        };
      }
    ];

    boot.binfmt = {
      emulatedSystems = [
        "aarch64-linux"
        "armv7l-linux"
        "armv6l-linux"
      ];
    };

    # Late-mounting service
    # systemd.services.mount-bcachefs = {
    #   description = "Mount bcachefs test filesystem";
    #   path = [
    #     pkgs.bcachefs-tools
    #     pkgs.util-linux
    #     pkgs.gawk
    #   ];

    #   # Start after basic system services are up
    #   after = [
    #     "network.target"
    #     "local-fs.target"
    #     "multi-user.target"
    #   ];

    #   # Don't consider boot failed if this service fails
    #   wantedBy = [ "multi-user.target" ];

    #   # Service configuration
    #   serviceConfig = {
    #     Type = "oneshot";
    #     RemainAfterExit = true;
    #     ExecStartPre = "+${pkgs.coreutils}/bin/mkdir -p ${cfg.mountpoint}";
    #   };

    #   # The actual mount script
    #   script = ''
    #     # Mount the filesystem if not already mounted
    #     if ! mountpoint -q ${cfg.mountpoint}; then
    #       UUID=$(bcachefs show-super ${cfg.bcachefsInitDevice} | grep Ext | awk '{print $3}')
    #       mount -t bcachefs UUID=$UUID ${cfg.mountpoint}
    #     fi
    #   '';

    # };

    # users.users.YOUR_USER.extraGroups = [ "tss" ];  # tss group has access to TPM devices

    environment.systemPackages = with pkgs; [
      lmdbCompact
      bcachefs-tools
      util-linux
      smartmontools
      nvme-cli
      lsof
      pciutils
      iperf3

      # k8s specific
      drbd
    ];

    environment.etc."rancher/k3s/registries.yaml".text = ''
      mirrors:
        "172.16.1.50:31872":
          endpoint:
            - "http://172.16.1.50:31872"
        # Same registry via its ClusterIP: resolution works (node resolver
        # routes the zone at CoreDNS), but containerd must be told the
        # endpoint is plaintext or it attempts HTTPS ("server gave HTTP
        # response to HTTPS client", 2026-11-12).
        "local-registry.registry.svc.cluster.local:5000":
          endpoint:
            - "http://local-registry.registry.svc.cluster.local:5000"
    '';

    # Node-level resolver with a cluster-zone route: image pulls run on the
    # host resolver, which otherwise cannot resolve *.svc.cluster.local (only
    # CoreDNS knows the zone — verified 2026-11-12; :latest + Always pulls
    # fail on every node without this). resolved keeps the LAN nameservers as
    # upstreams and routes ONLY the cluster domains at CoreDNS (k3s service IP
    # is stable cluster-wide). Host resolv.conf becomes the resolved stub;
    # pod DNS is unaffected (kubelet uses its own clusterDNS config).
    # NOTE: this replaces the static networking.nameservers resolv.conf — the
    # same servers move into resolved's upstreams/fallbacks below.
    services.resolved = mkIf cfg.allFeatures {
      enable = true;
      settings.Resolve = {
        # Route ONLY the cluster domains at CoreDNS (k3s service IP, stable
        # cluster-wide); everything else goes to the LAN/public upstreams.
        DNS = [ "10.43.0.10" ];
        FallbackDNS = [ "172.16.1.1" "1.1.1.1" "9.9.9.9" ];
        Domains = [ "~svc.cluster.local" "~cluster.local" ];
      };
    };

    fileSystems."/mnt/local-provisioner" = mkIf cfg.allFeatures {
      device = "/mnt/pool/k8s";
      fsType = "none";
      options = [ "bind" ];
    };

    fileSystems."/mnt/local-provisioner/host" = mkIf cfg.allFeatures {
      device = "/opt/local-provisioner";
      fsType = "none";
      options = [ "bind" ];
    };

    # fileSystems."/mnt/pool" =
    #   { device = "UUID=27cac550-3836-765c-d107-51d27ab4a6e1";
    #     fsType = "bcachefs";
    #   };

    services.comin =
      let
        livelinessCheck = pkgs.writeShellApplication {
          name = "comin-liveliness-check";
          runtimeInputs = [
            pkgs.iputils
            pkgs.dnsutils
            pkgs.coreutils
          ];
          text = ''
            echo "--- Starting Health Checks ---"

            echo "Pinging DNS server 1.1.1.1..."
            ping -c 5 1.1.1.1

            echo "Pinging gateway 172.16.1.1..."
            ping -c 5 172.16.1.1

            echo "Checking DNS resolution for google.com..."
            dig +short google.com

            echo "Checking sshd service status..."
            systemctl is-active --quiet sshd

            echo "Checking disk space usage..."
            df -h /

            echo "--- Health Checks Complete ---"
          '';
        };
      in
      {
        enable = false;
        remotes = [
          {
            name = "origin";
            url = "https://github.com/projectinitiative/dotfiles.git";
            branches.main.name = "main";
            poller = {
              random_delay = cfg.cominPollerRandomDelay;
            };

          }
        ];
        livelinessCheckCommand = "${livelinessCheck}/bin/comin-liveliness-check";
      };

    services.openssh = {
      enable = true;
      # Disable password-based authentication for security.
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false; # Disables keyboard-interactive auth, often a fallback for passwords.
        PermitRootLogin = "prohibit-password"; # Allows root login with a key, but not a password.
      };
    };

    projectinitiative = {

      suites = {
        monitoring = mkIf cfg.allFeatures enabled;
        loft = {
          enable = true;
          enableClient = true;
        };
        attic = mkIf cfg.allFeatures {
          enableClient = false;
        };
        bcachefs-utils = mkIf cfg.allFeatures {
          enable = true;
          parentSubvolume = "/mnt/pool";
          retention = {
            hourly = 6;
            daily = 7;
            weekly = 4;
            monthly = 1;
            yearly = 0;
          };
        };
      };

      services = {

        # monitoring.alloy.enable = mkForce false;

        eternal-terminal = mkIf cfg.allFeatures enabled;

        tpm = mkIf cfg.allFeatures enabled;

        # filesystem level options
        # 2026-10-23: cache.nvme1 was 90%+ full with ~400-900GB/node of
        # pending compression+rebalance (RISK-0031). Changes:
        # - promote_target -> cache.ssd1: read promotion lands on the SATA
        #   SSD (its intended role) instead of filling the NVMe.
        # - metadata_target -> cache.nvme1: metadata writes on NVMe
        #   (matches capstan3's existing live value).
        # NOTE: do NOT change background_compression here — any level
        # change re-queues the ENTIRE pool for recompression at the new
        # level. Leave zstd:15 and let the existing reconcile drain.
        bcachefs-fs-options = mkIf cfg.allFeatures {
          settings = {
            "27cac550-3836-765c-d107-51d27ab4a6e1" = {
              foreground_target = "cache.nvme1";
              background_target = "hdd";
              promote_target = "cache.ssd1";
              metadata_target = "cache.nvme1";
            };
          };
        };

        # monthly data scrub (upstream NixOS default cadence — weekly was
        # extra read load on an already saturated pool; bcachefs 1.39.x
        # also auto-scrubs journal entries during recovery). Telegram
        # notifications off until the sops tokens are wired per node.
        # mkForce: the bcachefs-utils suite (enabled on capstan2/3) sets a
        # twice-monthly schedule + duplicated mountpoint list; monthly and a
        # single target are what we want here.
        bcachefsScrubAuto = mkIf cfg.allFeatures {
          enable = true;
          targetMountPoints = lib.mkForce [ cfg.mountpoint ];
          schedule = lib.mkForce "monthly";
          notifyOnStart = false;
          notifyOnSuccess = false;
          notifyOnFailure = false;
        };

        # specific file settings
        bcachefsFileOptions = mkIf cfg.allFeatures {
          enable = true;
          jobs = {
            # This is a custom, descriptive name for your job.
            k8s-nvme-cache = {

              # The directory to apply options to.
              path = "/mnt/pool/k8s/nvme-cache";

              # Set the schedule using a systemd OnCalendar expression.
              onCalendar = "daily"; # Runs at 00:00 every day.

              # The bcachefs file options to set.
              fileOptions = {
                background_target = "cache";
                foreground_target = "cache";
                promote_target = "cache";
              };
            };
            k8s-hdd = {

              # The directory to apply options to.
              path = "/mnt/pool/k8s/hdd";

              # Set the schedule using a systemd OnCalendar expression.
              onCalendar = "daily"; # Runs at 00:00 every day.

              # The bcachefs file options to set.
              fileOptions = {
                background_target = "hdd";
                foreground_target = "hdd";
                promote_target = "hdd";
              };
            };
          };
        };

        health-reporter = mkIf cfg.allFeatures {
          enable = false;
          telegramTokenPath = config.sops.secrets.health_reporter_bot_api_token.path;
          telegramChatIdPath = config.sops.secrets.telegram_chat_id.path;
          excludeDrives = [
            "loop"
            "ram"
            "sr"
          ]; # Default exclusions
          reportTime = "08:00"; # Send report at 8 AM
          checkReadOnlyMounts = [ cfg.mountpoint ];
        };

        k8s = mkIf cfg.allFeatures {
          enable = true;
          tokenFile = sops.secrets.k8s_token.path;
          isFirstNode = cfg.isFirstK8sNode;
          nodeIp = cfg.k8sNodeIp;
          nodeIface = cfg.k8sNodeIface;
          serverAddr = cfg.k8sServerAddr;
          dataDir = cfg.k3sDataDir;
          networkType = "standard";
          role = "server";
          enableNvidiaContainerRuntime = cfg.nvidiaSupport;
          extraArgs = [
            # TLS configuration
            "--tls-san=172.16.1.50"

            # etcd hygiene on the local nvme home: bound WAL growth
            "--etcd-arg=--auto-compaction-mode=periodic"
            "--etcd-arg=--auto-compaction-retention=1h"

            # Security
            "--secrets-encryption"
            "--disable=traefik"
            "--disable local-storage"
          ];
          kubeVip = {
            enable = cfg.isFirstK8sNode;
            version = "v0.8.9";
            vip = "172.16.1.50";
            interface = "mgmnt";
          };
        };
      };

      system = {
        # Enable common base modules
        console-info.ip-display = enabled;
        nix-config = enabled;
      };

      networking = {
        mellanox = {
          enable = mkIf (cfg.bonding.mode == "mellanox") true;
          interfaces = [
            {
              device = "Mellanox Connect X-3";
              pciAddress = cfg.bonding.mellanoxPcieAddress;
              nics = [
                # "enp5s0"
                # "enp5s0d1"
                # "vmbr4"
              ]
              ++ cfg.bonding.members;
              mlnxPorts = [
                "1"
                "2"
              ];
              mode = "eth";
            }
            # You can add more interfaces as needed
          ];
        };
        tailscale = {
          enable = true;
          ephemeral = false;
          extraArgs = [
            # "--accept-routes=true"
            # "--advertise-routes=10.0.0.0/24"
            # "--snat-subnet-routes=false"
            "--accept-routes=false"
            "--advertise-routes="
            "--snat-subnet-routes=true"
          ];
        };
      };

    };
    # Dedicated cache directory for the Argo data ring. Root keeps the existing
    # /mnt/jfs-cache/argo cache; never let two mounts manage the same path.
    systemd.tmpfiles.rules = [
      "d /mnt/jfs-cache/argo-data 0755 root root -"
      "d /var/cache/ccache 0777 root root -"
    ];

    # Keep the 92G agent dir on the shared pool while k3s defaults data-dir to
    # local ext4. Idempotent: creates the agent symlink only when missing and pool copy
    # exists (fresh installs adopt the pool). No data movement while k3s runs.
    system.activationScripts.k3sAgentSymlink = {
      text = ''
        set -euo pipefail
        agent_pool=/mnt/pool/k3s/agent
        agent_local=/var/lib/rancher/k3s/agent
        if [ -d ''${agent_pool} ] && [ ! -e ''${agent_local} ]; then
          ln -s ''${agent_pool} ''${agent_local}
        fi
      '';
    };

    # Traditional networking configuration (minimal)
    # Submariner ports (4800/500/4500) and globalnet input rules come from the
    # shared services.k8s module.
    networking = {
      firewall = {
        allowedTCPPorts = [
          5201 # iperf
        ];
        # JuiceFS cache rings on the capstans use host networking on bond0.
        # Reserve TCP/13911-13920 for separate volume-scoped rings (root
        # 13911, data 13912); admit only capstan peers, never the LAN/pod CIDRs.
        # Opening the range does not activate additional rings or touch the VM.
        extraCommands = mkIf (!config.networking.nftables.enable) (
          concatMapStringsSep "\n" (peerIp: ''
            iptables -w -C nixos-fw -i bond0 -p tcp -s ${peerIp} --dport 13911:13920 -j nixos-fw-accept 2>/dev/null || \
              iptables -w -I nixos-fw 1 -i bond0 -p tcp -s ${peerIp} --dport 13911:13920 -j nixos-fw-accept
          '') [ "172.16.4.51" "172.16.4.52" "172.16.4.53" ]
        );
        extraInputRules = mkIf config.networking.nftables.enable (
          concatMapStringsSep "\n" (peerIp: ''
            iifname "bond0" ip saddr ${peerIp} tcp dport 13911-13920 accept comment "capstan JuiceFS cache ring peer"
          '') [ "172.16.4.51" "172.16.4.52" "172.16.4.53" ]
        );
      };
      # Disable DHCP globally
      useDHCP = false;

      # Clear interfaces (managed by systemd-networkd)
      interfaces = { };

      # Keep DNS configuration (upstreams now flow through systemd-resolved;
      # see services.resolved above — kept here for non-allFeatures fallback)
      nameservers = [
        "172.16.1.1"
        "1.1.1.1"
        "9.9.9.9"
      ];

      # Keep global networking settings
      # defaultGateway = "172.16.1.1";
      enableIPv6 = false;

      # Disable NetworkManager if you're using it
      networkmanager.enable = false;
    };

    # systemd-networkd configuration
    systemd.network = {
      # Enable systemd-networkd
      enable = true;

      # Bond configuration (conditionally included)
      netdevs = lib.mkIf (cfg.bonding.mode != "none") {
        "20-bond0" = {
          netdevConfig = {
            Name = "bond0";
            Kind = "bond";
          };
          bondConfig = {
            Mode = "802.3ad";
            MIIMonitorSec = "100ms";
            TransmitHashPolicy = "layer3+4";
            LACPTransmitRate = "fast";
          };
        };
      };

      links."10-mgmnt" = {
        matchConfig.PermanentMACAddress = cfg.interfaceMac;
        linkConfig.Name = "mgmnt";
      };

      # Network configurations - combining main interface and conditional bond setup
      networks = lib.mkMerge [
        # Main interface configuration (always included)
        {
          "11-mgmnt" = {
            matchConfig = {
              Name = "mgmnt";
            };
            networkConfig = {
              DHCP = "no";
              Gateway = "172.16.1.1";
              IPv6AcceptRA = "no";
            };
            address = [
              "${cfg.ipAddress}"
            ];
            # Add explicit route configuration
            routes = [
              {
                Gateway = "172.16.1.1";
                Destination = "0.0.0.0/0";
              }
            ];
          };
        }

        # Bond-related interfaces (conditionally included)
        (lib.mkIf (cfg.bonding.mode != "none") (
          # Merge separate bond member configurations for each interface
          lib.mkMerge [
            # Dynamic bond member configurations from bondMembers list
            (lib.listToAttrs (
              map (
                mac:
                let
                  # Sanitize MAC address for the systemd unit name
                  sanitizedMac = lib.replaceStrings [ ":" ] [ "-" ] mac;
                in
                {
                  # e.g., name = "30-bond-member-00-1A-2B-3C-4D-5E"
                  name = "30-bond-member-${sanitizedMac}";
                  value = {
                    matchConfig = {
                      # Match the interface by its permanent hardware address
                      PermanentMACAddress = mac;
                    };
                    networkConfig = {
                      Bond = "bond0";
                    };
                    linkConfig = {
                      MTUBytes = "9000";
                    };
                  };
                }
              ) cfg.bonding.members
            ))

            # Bond interface configuration
            {
              "40-bond0" = {
                matchConfig = {
                  Name = "bond0";
                };
                networkConfig = {
                  DHCP = "no";
                  IPv6AcceptRA = "no";
                };
                # MTU needs to be in linkConfig, not networkConfig
                linkConfig = {
                  MTUBytes = "9000";
                };
                address = [
                  "${cfg.bonding.ipAddress}/24"
                ];
              };
            }
          ]
        ))
      ];
    };

    systemd.services.bond-ethtool = mkIf (cfg.bonding.mode != "none") {
      description = "Disable GRO and GSO for bond0 and its members";
      after = [ "sys-devices-virtual-net-bond0.device" ];
      requires = [ "sys-devices-virtual-net-bond0.device" ];
      wantedBy = mkIf cfg.allFeatures [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        #!${pkgs.bash}/bin/bash
        set -euo pipefail
        ${pkgs.ethtool}/bin/ethtool -K bond0 gso off gro off
        # The file might not exist if there are no slaves, so handle that gracefully.
        if [ -f /sys/class/net/bond0/bonding/slaves ]; then
          for iface in $(cat /sys/class/net/bond0/bonding/slaves); do
            ${pkgs.ethtool}/bin/ethtool -K "$iface" gso off gro off
          done
        fi
      '';
    };

    # systemd.services.nvme-debug-collector = {
    #   description = "Collect NVMe debug, kernel trace events, and SMART logs";
    #   after = [ "network.target" ];
    #   wantedBy = mkIf cfg.allFeatures [ "multi-user.target" ];
    #   serviceConfig = {
    #     Type = "simple";
    #     ExecStart = "${nvmeDebugCollector}/bin/nvme-debug-collector";
    #     Restart = "always";
    #     StandardOutput = "journal";
    #     StandardError = "journal";
    #     User = "root";
    #     Group = "root";
    #   };
    # };

  };
}
