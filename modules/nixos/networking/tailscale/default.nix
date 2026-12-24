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
  cfg = config.${namespace}.networking.tailscale;

  # Select the auth key. Precedence:
  #   1. an explicit path (e.g. delivered at runtime by an agent such as Infisical)
  #   2. sops (the historical default for homelab hosts)
  #   3. null -> no autoconnect; authenticate interactively with `tailscale up`
  tailscale_key =
    if cfg.authKeyFile != null then
      cfg.authKeyFile
    else if cfg.useSops then
      if cfg.ephemeral then
        config.sops.secrets.tailscale_ephemeral_auth_key.path
      else
        config.sops.secrets.tailscale_auth_key.path
    else
      null;
  # DNS policy (cfg.acceptDns):
  #   false (default) — tailscaled must not change the host resolver. The
  #     tailscale-dns service below points split-DNS traffic at Quad100 via
  #     systemd-resolved and watches the local API event stream.
  #   true — tailscaled owns /etc/resolv.conf (100.100.100.100). Required on
  #     hosts where apps bypass systemd-resolved by reading /etc/resolv.conf
  #     directly (WSL generates it with the NAT resolver), where per-link
  #     split DNS is invisible to them (kubectl/Go resolvers). The split-DNS
  #     service is not configured in that mode.
  # Drop host-level accept-dns overrides from extraArgs so this policy cannot
  # be accidentally changed back via extraArgs (dinghy/wharfmaster carry dead
  # "--accept-dns=true" entries that were silently stripped for years).
  tailscale_flags = [
    "--accept-dns=${if cfg.acceptDns then "true" else "false"}"
  ]
  ++ filter (arg: !hasPrefix "--accept-dns=" arg) cfg.extraArgs;
in
{
  # ===============================================================
  # Your options block is untouched. No changes needed here.
  # ===============================================================
  options.${namespace}.networking.tailscale = with types; {
    enable = mkBoolOpt false "Whether or not to enable tailscale";
    ephemeral = mkBoolOpt true "Use ephemeral node key for tailscale";
    extraArgs = mkOpt (listOf str) [ ] "Additional arguments to pass to tailscale.";
    tailnetDomains =
      mkOpt (listOf str) [ "taildeab2.ts.net" "tail3ca65a.ts.net" ]
        "Tailnet DNS domains to route to Tailscale's local resolver (Quad100). List every tailnet whose peers are visible on this node: MagicDNS names resolve under each tailnet's own suffix, and a peer shared from another tailnet (e.g. *.tail3ca65a.ts.net seen from taildeab2.ts.net) is only answered by Quad100, never by the LAN resolver.";
    acceptDns =
      mkBoolOpt false
        "Let tailscaled manage host DNS (/etc/resolv.conf takeover). Keep false on hosts using the tailscale-dns split-DNS service; set true on WSL or wherever apps read /etc/resolv.conf directly.";
    useSops = mkBoolOpt true "Whether to source the tailscale auth key from sops.";
    authKeyFile =
      mkOpt (nullOr path) null
        "Explicit path to a tailscale auth key. Takes precedence over sops. If null and useSops is false, no autoconnect is configured.";
  };

  # ===============================================================
  # The entire 'config' block is replaced.
  # It now configures the official nixpkgs module instead of
  # creating its own systemd service.
  # ===============================================================
  config = mkIf cfg.enable {
    services.tailscale = {
      # Enable the official tailscale daemon and autoconnect service
      enable = true;

      # Keep the WireGuard UDP port closed by default — the host decides.
      # Hosts that need direct (non-DERP) peer connections should override
      # with services.tailscale.openFirewall = true; in their host config.
      openFirewall = mkDefault false;

      # Only set authKeyFile when we actually have a key; otherwise tailscaled
      # runs without autoconnect and the admin can `tailscale up` interactively.
      authKeyFile = mkIf (tailscale_key != null) tailscale_key;

      # Keep host DNS management in the host resolver. The local Quad100
      # resolver remains available for MagicDNS when accept-dns is disabled.
      extraUpFlags = tailscale_flags;

      # Set a sensible default required for subnet routing.
      # You can override this in your host config if needed, e.g.,
      # services.tailscale.useRoutingFeatures = "both";
      useRoutingFeatures = "server";

      # Apply the same setting on subsequent `tailscale set` invocations,
      # while retaining any host-specific flags.
      extraSetFlags = tailscale_flags;
    };

    services.resolved.enable = true;
    # Split-DNS-without-takeover only makes sense while tailscaled does NOT
    # own the host resolver; skip it entirely when acceptDns is enabled.
    systemd.services.tailscale-dns = mkIf (!cfg.acceptDns) {
      description = "Configure Tailscale split DNS without host DNS takeover";
      wantedBy = [
        "multi-user.target"
        "tailscaled.service"
      ];
      bindsTo = [
        "tailscaled.service"
        "systemd-resolved.service"
      ];
      partOf = [
        "tailscaled.service"
        "systemd-resolved.service"
      ];
      after = [
        "tailscaled.service"
        "systemd-resolved.service"
      ];
      serviceConfig = {
        Type = "simple";
        Restart = "always";
        RestartSec = "2s";
      };
      script = ''
        apply_dns() {
          if ${pkgs.iproute2}/bin/ip link show tailscale0 >/dev/null 2>&1; then
            ${pkgs.systemd}/bin/resolvectl dns tailscale0 100.100.100.100
            # Route each configured tailnet domain to Quad100. MagicDNS
            # names resolve under the tailnet's own suffix, and peers shared
            # from a second tailnet (e.g. *.tail3ca65a.ts.net visible on a
            # taildeab2 node) are answered only by Quad100, not the LAN
            # resolver. Deliberately NOT ~ts.net: the public ts.net apex
            # (76.76.21.21) must keep resolving via the LAN resolver.
            # The unqualified domains double as search domains, preserving
            # single-label lookups such as `s3` or `anchor`.
            ${pkgs.systemd}/bin/resolvectl domain tailscale0 ${
              concatMapStringsSep " " (d: "'~${d}' '${d}'") cfg.tailnetDomains
            }
            # tailscaled's resolved integration re-claims tailscale0 as the
            # node's DEFAULT DNS route on every restart (RouteAll/accept-routes
            # behavior). With --accept-dns=false Quad100 has no upstreams, so
            # a default route here SERVFAILs every public lookup and deadlocks
            # tailscaled's own control-plane connection (observed 2026-11-11
            # on lightship-atx: 8h of node-wide DNS failure after a reboot).
            # Always reset it: Quad100 answers only MagicDNS names.
            ${pkgs.systemd}/bin/resolvectl default-route tailscale0 no
          fi
        }

        # The initial-state bit causes one immediate event; subsequent netmap
        # changes notify us when tailscaled internally resets its empty DNS
        # configuration, without a periodic polling loop.
        while true; do
          apply_dns
          ${pkgs.curl}/bin/curl --silent --no-buffer --show-error \
            --unix-socket /run/tailscale/tailscaled.sock \
            'http://local-tailscaled.sock/localapi/v0/watch-ipn-bus?mask=266' |
            while IFS= read -r event; do
              case "$event" in
                *'"NetMap":'*|*'"State":'*) apply_dns ;;
              esac
            done
          sleep 2
        done
      '';
    };

  };
}
