{
  channels,
  inputs,
  ...
}:
final: prev: {
  # FEX from upstream FEX-2612 (the flake's nixpkgs snapshot ships 2604).
  # Motivation: FEX is the primary x86_64 emulation engine for this estate;
  # the nixpkgs 2604 JIT crashes Go 1.24+ binaries (sops, esbuild — known
  # upstream limitation, see tnk4on/podman-fex TEST-RESULTS). FEX-2612 has
  # eight months of JIT/signal fixes; this build exists to verify whether
  # the Go crash is fixed upstream. If 2612 still crashes on Go 1.24+, the
  # limitation is upstream and non-configurable.
  #
  # postInstall keeps a FEXInterpreter symlink: FEX-2608 removed the
  # deprecated FEXInterpreter name (binary is now just `FEX`), but the
  # hardware.fex module references it so hosts don't need per-version
  # interpreter paths.
  fex = prev.fex.overrideAttrs (old: {
    version = "2612";
    src = final.fetchFromGitHub {
      owner = "FEX-Emu";
      repo = "FEX";
      tag = "FEX-2612";
      hash = "sha256-W89ztTxf3JE8tuzHzmSa6krheiBYoteaTgLAtexnqvw=";
      leaveDotGit = true;
      postFetch = ''
        cd $out
        git reset

        # Only fetch required submodules
        git submodule update --init --depth 1 \
          External/Vulkan-Headers \
          External/drm-headers \
          External/rpmalloc \
          External/jemalloc_glibc \
          External/vixl \
          External/unordered_dense \
          Source/Common/cpp-optparse

        find . -name .git -print0 | xargs -0 rm -rf

        # Remove some more unnecessary directories
        rm -r \
          External/vixl/src/aarch32 \
          External/vixl/test
      '';
    };
    patches = [ ];
    postInstall =
      (old.postInstall or "") + ''
        ln -sf FEX $out/bin/FEXInterpreter
      '';
  });
}
