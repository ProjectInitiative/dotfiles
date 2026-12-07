{
  channels,
  inputs,
  ...
}:
final: prev: {
  # claude-code is a prebuilt Bun standalone executable. Its nixpkgs
  # derivation runs a versionCheckPhase that EXECUTES the binary, which
  # segfaults when the derivation is built under emulation (Bun does
  # stack/JSP tricks qemu-user does not survive — verified 2026-12-07
  # building the x86_64 cargohold host from the aarch64 slu-wsl guest).
  # The binary itself runs natively on its real x86_64 host, so only skip
  # the check when the build platform differs from the target (emulated or
  # cross builds); native builds keep their sanity check.
  claude-code = prev.claude-code.overrideAttrs (old: {
    doInstallCheck =
      prev.stdenv.buildPlatform == prev.stdenv.hostPlatform;
  });
}
