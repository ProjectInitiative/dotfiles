{
  channels,
  inputs,
  ...
}:
final: prev: {
  # nixpkgs 26.05 ships pam_rssh 1.2.0, which does not enforce the FIDO2
  # user-presence bit and has no `cue` option. 1.2.3-rc2 rejects sk-*
  # signatures whose user-presence flag is clear and supports the touch cue.
  pam_rssh = final.rustPlatform.buildRustPackage rec {
    pname = "pam_rssh";
    version = "1.2.3-rc2";

    src = final.fetchFromGitHub {
      owner = "z4yx";
      repo = "pam_rssh";
      tag = "v${version}";
      hash = "sha256-AK+0TvEqAysxz7fyi8FVoq22kUCw976ARnegzA6NMoU=";
      fetchSubmodules = true;
    };

    cargoHash = "sha256-hECaJs/iAa854yNnKxjBpR3Q/gWlEPHOmZvqq4+ijKM=";

    nativeBuildInputs = [
      final.pkg-config
      final.rustPlatform.bindgenHook
    ];

    buildInputs = [
      final.openssl
      final.pam
    ];

    postPatch = ''
      substituteInPlace src/auth_keys.rs \
        --replace-fail '/bin/echo' '${final.coreutils}/bin/echo' \
        --replace-fail '/bin/false' '${final.coreutils}/bin/false'
    '';

    checkFlags = [
      # Tries to find authorized_keys in /home/$USER.
      "--skip=tests::parse_user_authorized_keys"
      # OpenSSH 10 dropped DSA support.
      "--skip=sign_verify::test_dsa_sign_verify"
    ];

    nativeCheckInputs = [ final.openssh ];

    env.USER = "nixbld";

    preCheck = ''
      export HOME=$(mktemp -d)
      mkdir $HOME/.ssh
      ssh-keygen -q -N "" -t ecdsa -b 521 -f $HOME/.ssh/id_ecdsa521
      ssh-keygen -q -N "" -t ecdsa -b 384 -f $HOME/.ssh/id_ecdsa384
      ssh-keygen -q -N "" -t ecdsa -b 256 -f $HOME/.ssh/id_ecdsa256
      ssh-keygen -q -N "" -t ed25519 -f $HOME/.ssh/id_ed25519
      ssh-keygen -q -N "" -t rsa -f $HOME/.ssh/id_rsa
      export SSH_AUTH_SOCK=$HOME/ssh-agent.sock
      eval $(ssh-agent -a $SSH_AUTH_SOCK)
      ssh-add $HOME/.ssh/id_ecdsa521
      ssh-add $HOME/.ssh/id_ecdsa384
      ssh-add $HOME/.ssh/id_ecdsa256
      ssh-add $HOME/.ssh/id_ed25519
      ssh-add $HOME/.ssh/id_rsa
    '';

    meta = with final.lib; {
      description = "PAM module for authenticating via ssh-agent, written in Rust";
      homepage = "https://github.com/z4yx/pam_rssh";
      license = licenses.mit;
      platforms = platforms.linux;
      mainProgram = "pam_rssh";
    };
  };
}
