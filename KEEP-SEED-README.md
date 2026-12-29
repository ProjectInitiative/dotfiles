# keep-iad-{1,2,3} seed dir — nixos-anywhere --extra-files staging

## What the seed dir is

`--extra-files <dir>` copies **the contents of `<dir>` verbatim onto the
target's filesystem root** at install time. So the tree inside must mirror
the absolute paths the keep role expects on the node:

```
seed/
└── var/
    └── lib/
        └── infisical/                  ← agent CREDENTIAL dir (0700)
            ├── client-id               ← universal-auth Client ID
            └── client-secret           ← universal-auth Client Secret
```

## File formats (exact)

| file | content | how to generate |
|---|---|---|
| `var/lib/infisical/client-id` | the Machine Identity Client ID, e.g. `2f4a...` (UUID-ish) | Infisical → Machine Identities → your identity → Client ID (copy) |
| `var/lib/infisical/client-secret` | the Client Secret (long base64-ish string) | same page → Client Secret (shown once at creation) |

**Critical formatting rules:**
- **NO trailing newline** in any file — use `printf '%s'` not `echo`.
  A trailing newline in client-id/secret makes agent auth fail.
- Plain text files, UTF-8, no BOM.
- Permissions: `chmod 700` on the dir, `chmod 600` on both files.

## What does NOT go in the seed dir

The Infisical secrets (`TAILSCALE_AUTH_KEY`, `K3S_TOKEN`) live **server-side**
in the Infisical project (`prod` environment, `/KEEP` folder). The agent
fetches and renders them to `/var/lib/infisical-secrets/` on the node after it
authenticates. There is **no `user_password`** and no password hash anywhere:
the user account and root are locked (`hashedPassword = "!"`,
`users.mutableUsers = false`). SSH login accepts the plain `ssh-ed25519` key
plus the two `sk-ssh-ed25519@openssh.com` FIDO2 keys in
`modules/nixos/security/fido2-sudo/keys.nix`. `sudo` is FIDO2-touch-only via
`pam_rssh` + a forwarded ssh-agent using those same sk-* keys: sshd allows
agent forwarding so `sudo` can ask your local agent to sign, and `pam_unix`
is removed from the `sudo` PAM stack, so a password can never satisfy sudo.

## Build it (one-time)

```bash
mkdir -p seed/var/lib/infisical
printf '%s' "<CLIENT_ID>"     > seed/var/lib/infisical/client-id
printf '%s' "<CLIENT_SECRET>" > seed/var/lib/infisical/client-secret
chmod 700 seed/var/lib/infisical
chmod 600 seed/var/lib/infisical/*
```

## Provision (per node)

```bash
nixos-anywhere --flake ~/dotfiles#keep-iad-1 --extra-files seed root@<PUBLIC_IP>
```

## Verify (after ~3 min post-boot)

```bash
# load the FIDO2 key into your agent, then forward it (PermitRootLogin = "no")
ssh-add -L | grep -q sk-ssh-ed25519 || ssh-add ~/.ssh/id_ed25519_sk_primary
ssh -A kylepzak@<PUBLIC_IP> 'sudo systemctl is-active infisical-agent tailscaled && sudo ls /var/lib/infisical-secrets/'
# from a tailnet machine:
ssh -A kylepzak@keep-iad-1 && sudo -v
```

The YubiKey must be plugged in on the machine running ssh-agent and the FIDO2
key must be in that agent (`ssh-add -L` shows `sk-ssh-ed25519@openssh.com`),
and `sudo` must prompt for a touch. If `sudo` fails or asks for a password,
the FIDO2 key is not in the forwarded agent or the sudo PAM stack is
misconfigured.

## Delete after all 3 nodes verify

```bash
rm -rf seed
```
