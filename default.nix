{
  lib,
  pkgs,
  beam28Packages,
  releaseName ? "yellow_dog_worker",
  ...
}: let
  supportedReleases = ["yellow_dog_management" "yellow_dog_worker"];
  runtimeTools =
    if releaseName == "yellow_dog_management"
    then [pkgs.inotify-tools]
    else [pkgs.util-linux pkgs.coreutils pkgs.bash];
  versionLines = lib.splitString "\n" (builtins.readFile ./mix.exs);
  versionLine = builtins.head (builtins.filter (line: builtins.match "[[:space:]]+version:.*" line != null) versionLines);
  version = builtins.elemAt (lib.splitString "\"" versionLine) 1;

  src = lib.cleanSourceWith {
    src = ./.;
    filter = path: type: let
      relative = lib.removePrefix "${toString ./.}/" (toString path);
      topLevel = builtins.head (lib.splitString "/" relative);
    in
      lib.cleanSourceFilter path type
      && !(builtins.elem topLevel ["_build" "deps" "node_modules" ".trees" ".devenv" ".direnv" "data" "tmp" "nonode@nohost"])
      && !(builtins.elem relative [
        "apps/yellow_dog_management/priv/static/management-live.js"
        "apps/yellow_dog_management/priv/static/management.css"
      ])
      && !(lib.hasPrefix ".env" topLevel)
      && !(lib.hasInfix "/native/" relative && (lib.hasInfix "/target/" relative || lib.hasSuffix "/target" relative));
  };

  mixFodDeps = beam28Packages.fetchMixDeps {
    pname = "yellow-dog-phase1-mix-deps";
    inherit src version;
    hash = "sha256-CWPNcvSO4TGKDS4lNzCmxED+iIMNr9bmaUq6+aOk8/k=";
    mixEnv = "prod";
  };

  # Rustler precompiled downloads must be declared inputs to the sandboxed build.
  mdexTarget =
    {
      x86_64-linux = "x86_64-unknown-linux-gnu";
      aarch64-linux = "aarch64-unknown-linux-gnu";
    }.${
      pkgs.stdenv.hostPlatform.system
    };
  mdexHashes = {
    x86_64-linux = "8293c936c1251a691eafd7a6fdaf8b17d9e35f696d08de04b52d29e2f6df0aec";
    aarch64-linux = "613525f035b24b92f2ca2e52f65e541fa9871d1c11f68e0bbcf5a53a15a65f96";
  };
  mdexArtifact = pkgs.fetchurl {
    name = "libmdex_native_nif-v0.5.0-nif-2.15-${mdexTarget}.so.tar.gz";
    url = "https://github.com/leandrocp/mdex_native/releases/download/v0.5.0/libmdex_native_nif-v0.5.0-nif-2.15-${mdexTarget}.so.tar.gz";
    sha256 = mdexHashes.${pkgs.stdenv.hostPlatform.system};
  };

  # Use devenv's pinned glibc >= 2.43 for Vize without changing the runtime packages.
  managementAssets = import ./nix/management-assets.nix {
    inherit src version mdexArtifact;
    pkgs = import (builtins.fetchTree (builtins.fromJSON (builtins.readFile ./devenv.lock)).nodes.nixpkgs-stable.locked) {
      inherit (pkgs.stdenv.hostPlatform) system;
    };
  };
in
  assert builtins.elem releaseName supportedReleases;
    (beam28Packages.mixRelease {
      pname = releaseName;
      inherit version src mixFodDeps;
      mixReleaseName = releaseName;
      compileFlags = ["--warnings-as-errors"];
      preConfigure = ''
        export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH="$TMPDIR/rustler-precompiled"
        mkdir -p "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH"
        cp ${mdexArtifact} "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH/${mdexArtifact.name}"
      '';
      env = lib.optionalAttrs (releaseName == "yellow_dog_management") {
        YELLOW_DOG_MANAGEMENT_ASSETS = managementAssets;
      };
      passthru =
        {inherit mixFodDeps;}
        // lib.optionalAttrs (releaseName == "yellow_dog_management") {
          inherit managementAssets;
        };
      meta = {
        description = "Independent YellowDog Phase 1 ${releaseName}";
        mainProgram = releaseName;
        platforms = lib.platforms.linux;
      };
    }).overrideAttrs (previous: {
      postFixup =
        previous.postFixup
        + ''
          wrapProgram "$out/bin/${releaseName}" \
            --prefix PATH : ${lib.makeBinPath runtimeTools}
        '';
    })
