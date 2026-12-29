{
  lib,
  rustPlatform,
  openssh,
  makeWrapper,
}:
rustPlatform.buildRustPackage {
  pname = "ssh-pin-mux";
  version = "0.1.0";

  src = ./.;

  cargoLock.lockFile = ./Cargo.lock;

  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    ln -s ssh-pin-mux $out/bin/ssh-pin-askpass
    wrapProgram $out/bin/ssh-pin-mux \
      --set-default SSH_PIN_AGENT_BIN ${lib.getExe' openssh "ssh-agent"} \
      --set-default SSH_PIN_ADD_BIN ${lib.getExe' openssh "ssh-add"}
  '';

  meta = with lib; {
    description = "Race-free, zero-GUI terminal PTY mux and SSH_ASKPASS for OpenSSH FIDO2 keys";
    platforms = platforms.linux;
    mainProgram = "ssh-pin-mux";
  };
}
