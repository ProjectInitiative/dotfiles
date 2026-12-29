# Second server / control-plane node for the independent cloud cluster in OVH IAD.
#
# k3s is intentionally disabled here. See keep-iad-1 for the provisioning order:
# confirm the private interconnect first, then fill in the TODOs and enable k3s.
{
  config,
  namespace,
  ...
}:
{
  ${namespace}.hosts.keep = {
    enable = true;

    role = "server";
    isFirstK8sNode = false;

    # Join keep-iad-1 over Tailscale (mirrors the lighthouse clusters).
    k8sServerAddr = "https://100.83.104.37:6443";
    networkType = "tailscale";
    k8sEnable = true;

    # Unused with networkType = "tailscale" (k3s derives --node-ip from tailscale0).
    clusterInterface = "";
    nodeIp = "";
    nodeIface = "";

    publicIngress = false;

    # Tailscale-only SSH (verified on keep-iad-1 on 2026-12-29).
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
