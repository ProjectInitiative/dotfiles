{
  description = "NixOS configuration with multiple hosts using Snowfall";
  # nix run github:ogulcancelik/herdr

  inputs = {
    # NixPkgs
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    # nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    # NixPkgs Unstable
    unstable.url = "github:nixos/nixpkgs/nixos-unstable";
    # NixPkgs Master
    upstream.url = "github:nixos/nixpkgs/master";
    # NixPkgs Master
    ai-tools.url = "github:nixos/nixpkgs/master";

    # Official rust-lang toolchains (rust-bin), for packages needing a newer
    # cargo/rustc than this nixpkgs pin carries.
    rust-overlay.url = "github:oxalica/rust-overlay";

    # storytold ArtCraft suite (15 apps) + solidcraft — pinned-source builds
    # with the dbus.lib + desktop-integration fixes. Consumed via
    # inputs.artcraft.packages.${system}.<name>; see systems/.../thinkpad.
    # Local clone (build-software/custom-nix/artcraft-nix) so we control the
    # lockfile updates; switch back to github when the upstream rev catches up.
    artcraft.url = "github:ProjectInitiative/artcraft-nix";
    # artcraft.url = "path:/home/kylepzak/development/build-software/custom-nix/artcraft-nix";

    # omp (Oh My Pi) coding agent — parallel trial with pi (keel OQ-0040).
    # NOT following our nixpkgs: omp builds with bun2nix against its own pin.
    omp.url = "github:can1357/oh-my-pi";

    nix-amd-ai.url = "github:ProjectInitiative/nix-amd-ai";
    # nix-amd-ai.url = "path:/home/kylepzak/development/nix-amd-ai";

    k3s-pinned.url = "github:nixos/nixpkgs/nixos-26.05";

    # Home Manager
    home-manager.url = "github:nix-community/home-manager/release-26.05";
    # home-manager.url = "github:nix-community/home-manager/release-24.11";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    # macOS Support
    darwin.url = "github:lnl7/nix-darwin/nix-darwin-26.05";
    darwin.inputs.nixpkgs.follows = "nixpkgs";

    # Hardware Configuration
    nixos-hardware.url = "github:nixos/nixos-hardware";

    # Rust jit-auth — temporary authenticated shells (Bitwarden / OpenBao / Infisical)
    jit-auth.url = "github:ProjectInitiative/jit-auth";

    # Visage — Face authentication (trial) — Rust PAM face-auth daemon.
    # Fork branch fix-stack = upstream main + the two lock-screen wedge fixes:
    #   PR #127 deadline-bounded PAM retry (first unlock after lid-open)
    #   + D-Bus activation file (ServiceUnknown race after resume, #123)
    visage.url = "github:ProjectInitiative/visage/fix-stack";

    # Package pinning:
    # old nixpkgs just for bambu-studio
    nixpkgs-bambu.url = "github:NixOS/nixpkgs/4697fbbba609";

    # NixOS-WSL (SLU WSL guest; plain NixOS in a WSL2 VM on the Surface
    # Laptop Ultra — aarch64 native, used to build/test arm64 host-level
    # builds without touching the real SLU bare-metal config).
    nixos-wsl.url = "github:nix-community/NixOS-WSL/2605.7.2";
    nixos-wsl.inputs.nixpkgs.follows = "nixpkgs";

    # pull in base image builder
    nixos-on-arm = {
      url = "github:ProjectInitiative/nixos-on-arm";
    };

    wrappers.url = "github:lassulus/wrappers";

    # GitOps
    comin = {
      # url = "github:projectinitiative/comin";
      # url = "github:projectinitiative/comin/wip/liveliness-and-bugs";
      url = "github:projectinitiative/comin/wip/manual-rollback";
    };

    # Generate System Images
    nixos-generators.url = "github:nix-community/nixos-generators";
    nixos-generators.inputs.nixpkgs.follows = "nixpkgs";

    # disko
    disko.url = "github:nix-community/disko";
    # disko.url = "github:projectinitiative/disko/update-device";
    # disko.url = "git+file:///home/kylepzak/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs";

    # Secrets management
    sops-nix.url = "github:Mic92/sops-nix";
    # agenix.url = "github:ryantm/agenix";

    # Snowfall Lib
    # snowfall-lib.url = "path:/home/kylepzak/snowfall-lib";
    snowfall-lib.url = "github:projectinitiative/snowfall-lib/pi-lib";
    # snowfall-lib.url = "github:snowfallorg/lib?ref=v3.0.3";
    # snowfall-lib.url = "path:/home/short/work/@snowfallorg/lib";
    snowfall-lib.inputs.nixpkgs.follows = "nixpkgs";

    # Snowfall Flake
    # flake.url = "github:snowfallorg/flake?ref=v1.4.1";
    # flake.inputs.nixpkgs.follows = "unstable";

    # flake compat
    flake-compat = {
      url = "github:edolstra/flake-compat";
      flake = false;
    };

    # # Snowfall Drift
    # drift.url = "github:snowfallorg/drift";
    # drift.inputs.nixpkgs.follows = "nixpkgs";

    # Comma
    comma.url = "github:nix-community/comma";
    comma.inputs.nixpkgs.follows = "unstable";

    # System Deployment
    deploy-rs.url = "github:serokell/deploy-rs";
    deploy-rs.inputs.nixpkgs.follows = "nixpkgs";

    # Run unpatched dynamically compiled binaries
    nix-ld.url = "github:Mic92/nix-ld";
    nix-ld.inputs.nixpkgs.follows = "unstable";

    # Binary Cache
    loft = {
      url = "github:projectinitiative/loft";
    };

    attic = {
      url = "github:projectinitiative/attic/feature/updates";
      # url = "path:/home/kylepzak/development/custom-nix/attic";
      # url = "github:zhaofengli/attic";

      # FIXME: A specific version of Rust is needed right now or
      # the build fails. Re-enable this after some time has passed.
      inputs.nixpkgs.follows = "unstable";
      inputs.nixpkgs-stable.follows = "nixpkgs";
    };

    # Backup management
    # icehouse = {
    #   url = "github:snowfallorg/icehouse?ref=v1.1.1";
    #   inputs.nixpkgs.follows = "nixpkgs";
    # };

    # formatter
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Yubikey Guide
    yubikey-guide = {
      url = "github:drduh/YubiKey-Guide";
      flake = false;
    };

    # GPG default configuration
    gpg-base-conf = {
      url = "github:drduh/config";
      flake = false;
    };

    # Public SSH keys
    ssh-pub-keys = {
      url = "https://github.com/projectinitiative.keys";
      flake = false;
    };

    # FireFox extentions
    firefox-addons = {
      url = "gitlab:rycee/nur-expressions?dir=pkgs/firefox-addons";
      # inputs.nixpkgs.follows = "nixpkgs";
    };

    claude-desktop = {
      url = "github:k3d3/claude-desktop-linux-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    rockpi-quad = {
      # url = "path:/home/kylepzak/development/build-software/rockpi-quad";
      url = "github:ProjectInitiative/rockpi-quad/wip/convert-to-nix";
      # inputs.nixpkgs.follows = "nixpkgs";
      # inputs.nixos-hardware.follows = "nixos-hardware";
    };

    nixos-avf = {
      url = "github:projectinitiative/nixos-avf";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-on-droid = {
      url = "github:nix-community/nix-on-droid";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    dcc-ex = {
      url = "github:projectinitiative/dcc-ex";
    };

    faucet-nix = {
      url = "github:ProjectInitiative/faucet-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    herdr = {
      url = "github:ogulcancelik/herdr";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # NVIDIA DGX Spark (GB10) hardware module — custom NVIDIA 6.17 kernel,
    # nvidia open driver, container toolkit, DGX dashboard.
    # Reference copy pinned at vendor/nixos-dgx-spark (rev 07dfbef).
    nixos-dgx-spark = {
      url = "github:graham33/nixos-dgx-spark/07dfbef281c41f9289d461a22f36450c1f6dd7ac";
      inputs.nixpkgs.follows = "nixpkgs";
    };

  };

  outputs =
    inputs:
    let
      sourcePath = builtins.path {
        path = ./.;
        name = "projectinitiative-source";
      };
      crossHostNames = [
        "lightship-atx"
        "lightship-dal"
        "lightship-dfw"
        "wharfmaster"
        "stormjib"
        "topsail"
        "dcc-ex"
        "cutter"
        "watchman-idf"
        "watchman-mdf"
        "chronometer"
        "octant"
        "sextant"
        "astrolabe"
      ];

      lib = inputs.snowfall-lib.mkLib {
        inherit inputs;
        src = sourcePath;

        snowfall = {
          namespace = "projectinitiative";
          meta = {
            name = "projectinitiative";
            title = "projectinitiative";
          };

        };
      };

      mySrc = sourcePath;

      flake = lib.mkFlake {
        # export for debugging
        inherit lib;
        inherit inputs;
        debuglib = inputs.snowfall-lib.snowfall.internal-lib;
        debugFunctions =
          let
            debuglib = inputs.snowfall-lib.snowfall.internal-lib;
          in
          {
            # List all directories in your systems folder
            listSystemsDirectories =
              let
                systemsPath = "${toString mySrc}/systems";
              in
              builtins.attrNames (builtins.readDir systemsPath);

            # Get target directories for each architecture
            getArchitectureSystems =
              arch:
              let
                systemsPath = "${toString mySrc}/systems/${arch}";
                exists = builtins.pathExists systemsPath;
              in
              if exists then builtins.attrNames (builtins.readDir systemsPath) else [ ];

            # Check if targets have default.nix files
            checkDefaultNix =
              arch: target:
              let
                targetPath = "${toString mySrc}/systems/${arch}/${target}";
                defaultNixPath = "${targetPath}/default.nix";
              in
              builtins.pathExists defaultNixPath;

            # Your actual systems path
            systemsPath = "${toString mySrc}/systems";

            # Add this to your debug functions
            getDetailedSystemMetadata =
              let
                systems_root = "${toString mySrc}/systems";
                targets = debuglib.fs.get-directories systems_root;
                target_paths = builtins.map (t: builtins.unsafeDiscardStringContext t) targets;
              in
              {
                targets = target_paths;
                metadata = builtins.listToAttrs (
                  builtins.map (target: {
                    name = builtins.unsafeDiscardStringContext (builtins.baseNameOf target);
                    value = debuglib.system.get-target-systems-metadata target;
                  }) targets
                );
              };

            # Debug the create-systems function
            debugCreateSystems =
              let
                systems_root = "${toString mySrc}/systems";
                targets = debuglib.fs.get-directories systems_root;

                # This recreates the internal logic of create-systems
                fix_function = debuglib.internal.system-lib.fix;
                target_systems_metadata = builtins.concatMap (
                  target: debuglib.system.get-target-systems-metadata target
                ) targets;
              in
              {
                targets = builtins.map builtins.unsafeDiscardStringContext targets;
                systems_found = target_systems_metadata;
              };

            # And also check the final systems output
            getFinalSystems =
              let
                systems = debuglib.system.create-systems {
                  systems = { };
                  homes = { };
                };
              in
              builtins.attrNames systems;
          };

        channels-config = {
          allowUnfree = true;
          allowUnsupportedSystem = true;
          permittedInsecurePackages = [
            # Add any insecure packages you need
          ];
        };

        overlays = with inputs; [
          # flake.overlays.default
          # thaw.overlays.default
          # drift.overlays.default
          rust-overlay.overlays.default
        ];
        # modules = {
        #   nixos = lib.snowfall.module.create-modules {
        #     src = lib.snowfall.fs.get-snowfall-file "modules/common";
        #     # namespace = "projectinitiative";
        #   };
        # };

        supportedSystems = [
          "x86_64-linux"
          "x86_64-darwin"
          "aarch64-linux"
        ];

        systems = {
          targets = [
            "x86_64-linux"
            "x86_64-kubevirt"
            "x86_64-darwin"
            "aarch64-linux"
          ];
          hosts = {
            # New astrolabe: DGX Spark worker (aarch64), reusing the name and
            # .54 management IP of the retired x86 Strix Halo astrolabe.
            astrolabe = {
              system = "aarch64-linux";
            };
            wharfmaster = {
              system = "aarch64-linux";
            };
            stormjib = {
              system = "aarch64-linux";
            };
            dcc-ex = {
              system = "aarch64-linux";
            };
            sextant = {
              system = "aarch64-linux";
            };
            cutter = {
              system = "aarch64-linux";
            };
            chronometer = {
              system = "aarch64-linux";
            };
            # chronometer/sextant/octant/astrolabe form the DGX Spark cluster
            # (see systems/aarch64-linux/*/default.nix and
            # modules/nixos/hosts/dgx-spark/).
            watchman-idf = {
              system = "aarch64-linux";
            };
            watchman-mdf = {
              system = "aarch64-linux";
            };
            # Microsoft Surface Laptop Ultra (NVIDIA RTX Spark N1X, aarch64).
            # Heavy patch/module stack via modules/nixos/hardware/surface-laptop-ultra.
            surface-ultra = {
              system = "aarch64-linux";
            };
            # Surface Laptop Ultra WSL guest — plain aarch64 NixOS-WSL inside
            # Windows. Dev-tool standard estate; NO surface-ultra hardware
            # module (that stack is bare-metal only). Purpose: build/test
            # arm64 host-level builds on real arm hardware from this guest.
            slu-wsl = {
              system = "aarch64-linux";
            };
          };
          modules =
            let
              build-modules = lib.create-common-modules "modules/common";
              common-modules = (builtins.attrValues build-modules);
            in
            {
              inherit build-modules common-modules;

              nixos =
                with inputs;
                [
                  # <<< Add an inline module HERE to disable the nixpkgs one early >>>
                  (
                    {
                      config,
                      pkgs,
                      lib,
                      ...
                    }:
                    {
                      # Disable the atticd module provided by the nixpkgs input
                      disabledModules = [ "services/networking/atticd.nix" ];

                      options.projectinitiative.kernel.crossPackages = lib.mkOption {
                        type = lib.types.nullOr lib.types.raw;
                        default = null;
                        description = "Optional x86_64->aarch64 cross-compiled linuxPackages set used to auto-generate the <host>-cross flake output.";
                      };

                      config = {
                        # Provide hostPkgs for modules that expect it (like nixos-on-arm)
                        _module.args.hostPkgs = lib.mkDefault pkgs.buildPackages;

                        # The DGX Spark reference overlay disables the Jetson-only
                        # cuda_compat package on aarch64-linux. Without it,
                        # nixpkgs tries to unpack cuda_compat with src = null
                        # while cross-building the Spark system.
                        nixpkgs.overlays = lib.optional (
                          config.nixpkgs.system == "aarch64-linux"
                        ) inputs.nixos-dgx-spark.overlays.fixes;
                      };
                    }
                  )
                  disko.nixosModules.disko
                  home-manager.nixosModules.home-manager
                  comin.nixosModules.comin
                  # nix-ld.nixosModules.nix-ld
                  sops-nix.nixosModules.sops
                  loft.nixosModules.loft
                  # agenix.nixosModules.age
                  attic.nixosModules.atticd
                  dcc-ex.nixosModules.jmri-server
                  # (import ./encrypted/sops.nix)
                  rockpi-quad.nixosModules.rockpi-quad
                  faucet-nix.nixosModules.default
                  nix-amd-ai.nixosModules.default
                  nixos-dgx-spark.nixosModules.dgx-spark
                ]
                ++ common-modules;

              darwin =
                with inputs;
                [
                  # any darwin specific modules
                ]
                ++ common-modules;
            };
        };

        homes =
          let
            build-modules = lib.create-common-modules "modules/common";
            common-modules = (builtins.attrValues build-modules);
          in
          # build-homes = lib.create-common-modules "modules/common";
          # common-homes = (builtins.attrValues build-homes);
          {
            inherit build-modules common-modules;
            # inherit build-homes common-homes;
            modules =
              with inputs;
              [
                sops-nix.homeManagerModules.sops
                jit-auth.homeManagerModules.default
                # any home specific modules
              ]
              ++ common-modules;
          };

        # Example host-specific hardware modules
        # systems.hosts.thinkpad.modules = with inputs; [
        #   # Add hardware-specific modules
        #   # Example: nixos-hardware.nixosModules.lenovo-thinkpad-t14
        #   # nixos-hardware.nixosModules.thinkpad-t16-intel-i71260p
        # ];

        deploy = lib.mkDeploy {
          inherit (inputs) self;
          exclude = [
            # "stormjib"
            "thinkpad"
            "test"
            "dinghy"
            "capstan-test"
            "bcachefs-tester"
            "pawl"
            # "cargohold"
            "lightship-atx"
            # watchman-mdf: hardware arriving week of 2026-10-06 (Unifi alarm
            # bridge will live there) — deploy-enable when it lands.
            "watchman-mdf"
          ] ++ map (n: "${n}-cross") crossHostNames;
        };

        checks = builtins.mapAttrs (
          system: deploy-lib: deploy-lib.deployChecks inputs.self.deploy
        ) inputs.deploy-rs.lib;

        outputs-builder = channels: {
          formatter = (inputs.treefmt-nix.lib.evalModule channels.nixpkgs ./treefmt.nix).config.build.wrapper;
          checks.formatting = (inputs.treefmt-nix.lib.evalModule channels.nixpkgs ./treefmt.nix).config.build.check inputs.self;
        };
      };
    in
    flake
    // {
      # Pure <host>-cross siblings for aarch64 hosts that opt into
      # projectinitiative.kernel.crossPackages. Static key list avoids
      # evaluating every host in the flake on unrelated builds, and
      # extendModules preserves networking.hostName verbatim.
      nixosConfigurations =
        let
          mkCrossConfig =
            name:
            let
              base = flake.nixosConfigurations.${name};
            in
            base.extendModules {
              modules = [
                (
                  { lib, ... }:
                  {
                    boot.kernelPackages =
                      let
                        crossPkgs = base.config.projectinitiative.kernel.crossPackages;
                      in
                      assert crossPkgs != null;
                      lib.mkOverride 30 crossPkgs;
                  }
                )
              ];
            };
          crossConfigs = builtins.listToAttrs (
            map (name: {
              name = "${name}-cross";
              value = mkCrossConfig name;
            }) crossHostNames
          );
        in
        flake.nixosConfigurations // crossConfigs;

      packages = builtins.mapAttrs (
        system: pkgs:
        builtins.removeAttrs pkgs [ "homeConfigurations" ]
        // (
          if system == "x86_64-linux" then
            {
              argo-lite-image = import ./containers/argo-lite/image.nix {
                pkgs = import inputs.nixpkgs { inherit system; };
                home-manager = inputs.home-manager;
                herdr = inputs.herdr.packages.${system}.herdr;
                hmModules = flake.homeModules;
                namespace = "projectinitiative";
                authorizedKeys = builtins.readFile inputs.ssh-pub-keys;
              };
            }
          else
            { }
        )
      ) flake.packages;
    }
    // {
      # Add this line to expose self
      self = inputs.self;

      nixOnDroidConfigurations = {
        termux = inputs.nix-on-droid.lib.nixOnDroidConfiguration {
          pkgs = import inputs.nixpkgs { system = "aarch64-linux"; };
          modules = [
            ./systems/nix-on-droid/termux/default.nix
          ];
          extraSpecialArgs = {
            namespace = "projectinitiative";
            inputs = inputs;
          };
        };
      };
    };
}
