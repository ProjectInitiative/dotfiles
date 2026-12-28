{
  lib,
  stdenv,
  makeWrapper,
  age,
  age-plugin-fido2-hmac,
  age-plugin-yubikey,
  libfido2,
  passage,
  coreutils,
  gnused,
  gnugrep,
  findutils,
  bash,
  includeYubikeyPiv ? false,
}:

let
  runtimePath = lib.makeBinPath (
    [
      age
      age-plugin-fido2-hmac
      libfido2
      passage
      coreutils
      gnused
      gnugrep
      findutils
      bash
    ]
    ++ lib.optional includeYubikeyPiv age-plugin-yubikey
  );
in
stdenv.mkDerivation {
  pname = "fido2-keyring";
  version = "0.1.0";

  src = ./.;

  nativeBuildInputs = [ makeWrapper ];
  dontUnpack = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    install -Dm755 ${./fido2-keyring} $out/bin/fido2-keyring
    patchShebangs $out/bin
    wrapProgram $out/bin/fido2-keyring \
      --prefix PATH : ${lib.escapeShellArg runtimePath}

    for cmd in add rm ls set get reencrypt init; do
      cat > "$out/bin/fido2-keyring-$cmd" <<EOF
#!${bash}/bin/bash
exec "$out/bin/fido2-keyring" "$cmd" "\$@"
EOF
      chmod 755 "$out/bin/fido2-keyring-$cmd"
    done
    runHook postInstall
  '';

  meta = {
    description = "Multi-key FIDO2 + age local keyring (standard passage layout, PIN + touch only)";
    platforms = lib.platforms.unix;
  };
}
