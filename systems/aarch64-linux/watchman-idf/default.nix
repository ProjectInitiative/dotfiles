# Watchman-IDF — NanoPi NEO3 Plus (RK3528A) in the IDF room.
#
# The IDF UPS is USB-attached to this box; NUT (reporting-only, no shutdown
# duty) comes from the shared estate module. All common estate config lives
# in modules/nixos/hosts/watchman/ — this file is per-host bits only.
#
# Initial flash image:
#   nix build .#nixosConfigurations.watchman-idf.config.system.build.rockchipImages
{
  inputs,
  lib,
  namespace,
  ...
}:
{
  imports = inputs.nixos-on-arm.bootModules.nanopineo3plus;

  # SD-card/U-Boot image variants (option declared by the armBoot rockchip
  # module — lives here because it must not exist on hosts without armBoot).
  rockchip.image.buildVariants = {
    full = true;
    sdcard = true;
    ubootOnly = true;
  };

  networking.hostName = "watchman-idf";

  ${namespace} = {
    # Pure x86_64 -> aarch64 cross-compile via .#watchman-idf-cross.
    kernel.crossPackages = inputs.nixos-on-arm.linuxPackagesRK3528Cross.x86_64-linux;

    hosts.watchman = {
      enable = true;
    };
  };
}
