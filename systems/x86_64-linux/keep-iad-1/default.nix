# First server / control-plane node for the independent cloud cluster in OVH IAD.
#
# k3s is intentionally disabled here. The host, tailscale, firewall, and disko
# plumbing are provisioned first so the private interconnect can be inspected.
# Once you know the private NIC + IP scheme, set `clusterInterface`, `nodeIp`,
# and `nodeIface`, then flip `k8sEnable = true`.
{
  config,
  namespace,
  ...
}:
{
  ${namespace}.hosts.keep = {
    enable = true;

    role = "server";
    isFirstK8sNode = true;

    # Cluster networking over Tailscale (mirrors the lighthouse clusters).
    networkType = "tailscale";
    k8sEnable = true;

    # Unused with networkType = "tailscale" (k3s derives --node-ip from tailscale0).
    clusterInterface = "";
    nodeIp = "";
    nodeIface = "";

    # No public ingress until hardening tests pass.
    publicIngress = false;

    # Closed after verifying Tailscale SSH + FIDO2 sudo on 2026-12-29.
    provisioningPublicSsh = false;

    # Infisical Agent placeholders. Set the real project ID. Seed the
    # universal-auth credentials (/var/lib/infisical/client-id + client-secret)
    # at provision time via `nixos-anywhere --extra-files` (OQ-0021) — the
    # agent re-renders the tailscale/k3s secrets from then on. Sudo is FIDO2
    # touch-only (pam_rssh + forwarded ssh-agent); there is no user password.
    infisical = {
      enable = true;
      projectId = "4d361021-9235-415b-9ad7-fd8d74615bf8";
      environment = "prod";
      credentialsDir = "/var/lib/infisical";
    };
  };
}
