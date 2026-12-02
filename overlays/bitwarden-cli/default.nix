{ channels, inputs, ... }:

final: prev: {
  # bw unlock regression: CLI 2026.3.0–2026.4.x returns a session token but
  # never persists unlocked state (bitwarden/clients#20703); fixed in
  # 2026.7.0. The 26.05 channel carries 2026.4.2 — take the fixed CLI from
  # unstable (2026.11.1) until 26.05 backports past 2026.7.0.
  inherit (channels.unstable) bitwarden-cli;
}
