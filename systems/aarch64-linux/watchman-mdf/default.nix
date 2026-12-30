# Watchman-MDF — NanoPi NEO3 Plus (RK3528A) in the MDF room.
#
# All common estate config lives in modules/nixos/hosts/watchman/ — this
# file is per-host bits only.
#
# Initial flash image:
#   nix build .#nixosConfigurations.watchman-mdf.config.system.build.rockchipImages
#
# TODO: the Unifi alarm bridge moves here from its current home once the
# hardware is deployed (arriving the week of 2026-10-06).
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

  networking.hostName = "watchman-mdf";

  ${namespace} = {
    # Pure x86_64 -> aarch64 cross-compile via .#watchman-mdf-cross.
    kernel.crossPackages = inputs.nixos-on-arm.linuxPackagesRK3528Cross.x86_64-linux;

    hosts.watchman = {
      enable = true;
      # Inherits nut.enable = true (CyberPower PR1500LCDRT2U 0764:0601 is
      # USB-attached to this box).
    };
  };
}
