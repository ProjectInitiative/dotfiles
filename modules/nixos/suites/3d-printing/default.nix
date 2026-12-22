{
  options,
  config,
  pkgs,
  lib,
  namespace,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.suites."3d-printing";
  useNftables = config.networking.nftables.enable;

  # Bambu Lab LAN discovery uses SSDP/multicast. Open UDP 1990/2021 above,
  # and also accept inbound multicast on non-loopback (LAN) interfaces before
  # both the reverse-path filter and the input filter so discovery works
  # without manually entering the printer IP.
  iptablesMulticastRules = ''
    if iptables -w -t mangle -n -L nixos-fw-rpfilter >/dev/null 2>&1; then
      iptables -w -t mangle -C nixos-fw-rpfilter ! -i lo -d 224.0.0.0/4 -j RETURN 2>/dev/null || \
        iptables -w -t mangle -I nixos-fw-rpfilter 1 ! -i lo -d 224.0.0.0/4 -j RETURN
      ip6tables -w -t mangle -C nixos-fw-rpfilter ! -i lo -d ff00::/8 -j RETURN 2>/dev/null || \
        ip6tables -w -t mangle -I nixos-fw-rpfilter 1 ! -i lo -d ff00::/8 -j RETURN
    fi
    iptables -w -C nixos-fw ! -i lo -d 224.0.0.0/4 -j nixos-fw-accept 2>/dev/null || \
      iptables -w -I nixos-fw 1 ! -i lo -d 224.0.0.0/4 -j nixos-fw-accept
    ip6tables -w -C nixos-fw ! -i lo -d ff00::/8 -j nixos-fw-accept 2>/dev/null || \
      ip6tables -w -I nixos-fw 1 ! -i lo -d ff00::/8 -j nixos-fw-accept
  '';

  nftablesMulticastRules = ''
    iifname != "lo" ip daddr 224.0.0.0/4 accept comment "3D printer multicast discovery"
    iifname != "lo" ip6 daddr ff00::/8 accept comment "3D printer multicast discovery (IPv6)"
  '';
in
{
  options.${namespace}.suites."3d-printing" = with types; {
    enable = mkBoolOpt false "Whether or not to enable 3D printing host support (Bambu LAN discovery firewall rules).";
  };

  config = mkIf cfg.enable {
    networking.firewall.allowedUDPPorts = [
      1990
      2021
    ];

    networking.firewall.extraCommands = mkIf (!useNftables) iptablesMulticastRules;

    networking.firewall.extraReversePathFilterRules = mkIf useNftables nftablesMulticastRules;

    networking.firewall.extraInputRules = mkIf useNftables nftablesMulticastRules;
  };
}
