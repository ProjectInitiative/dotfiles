# Investigation Prompt: `loft` and `tailscaled` high idle CPU on `surface-ultra`

## Goal
Find out **why** `loft` and `tailscaled` are burning high CPU at desktop idle on `surface-ultra` (`aarch64-linux`), and propose the smallest safe fix.

## Observed Snapshot (2026-12-21, 2 s `top` window, 47 min uptime)
| Process | PID | Instant CPU | Total CPU time | Mem |
|---|---|---|---|---|
| `loft` | `4439` | **32.9%** | `2m33s` | `314 MB` |
| `.tailscaled-wra` | `2096` | **28.0%** | `4m16s` | `78 MB` |
| `napi/phy*` | `1342`, `1343` | `4.9%`, `2.9%` | `0m58s`, `0m22s` | kernel threads |

## Questions to Answer
1. **`loft`:**
   - Check `systemctl status loft` and `journalctl -u loft -n 80 --no-pager`.
   - Is it stuck retrying a sync/network call, watching a huge directory tree, running an expensive loop, or hitting a config/permission error?
2. **`tailscaled`:**
   - Check `systemctl status tailscaled`, `tailscale status`, and `journalctl -u tailscaled -n 80 --no-pager`.
   - Is it flapping DERP/control connections, running high MagicSock/netcheck traffic, relaying traffic, or looping on `systemd-resolved` / DNS? (Earlier during sleep/wake logs it repeatedly logged `control: trying bootstrapDNS(...)` and `Rebind; defIf=""`.)
3. **Are the two related** (e.g., `loft` generating traffic over `tailscale0`, driving both `tailscaled` and `napi/phy*`)?

## Constraints
- Read-only investigation first; do not rebuild or disable services without confirming with the user.
- Keep the final report concise with exact log lines and the smallest safe fix.
