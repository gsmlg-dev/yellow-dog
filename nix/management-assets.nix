{
  pkgs,
  src,
  version,
  mdexArtifact,
}: let
  inherit (pkgs.stdenv.hostPlatform) system;
  arch = pkgs.stdenv.hostPlatform.parsed.cpu.name;
  bundlerVersion = "10.1.18";
  bundlerUrl = "https://github.com/duskmoon-dev/duskmoon-bundler/releases/download/v${bundlerVersion}";
  native = base: name: hashes: {
    inherit name;
    path = pkgs.fetchurl {
      inherit name;
      url = "${base}/${name}";
      sha256 = hashes.${system};
    };
  };
  rust = crate: native bundlerUrl "lib${crate}_nif-v${bundlerVersion}-nif-2.15-${arch}-unknown-linux-gnu.so.tar.gz";

  # The release archives and checksums come from the locked Hex packages.
  nativeCache = pkgs.linkFarm "yellow-dog-management-asset-nifs" [
    {
      name = mdexArtifact.name;
      path = mdexArtifact;
    }
    (rust "oxc_ex" {
      x86_64-linux = "0cae25a7f6ac28026b761202d25810bf46563d81df7fcbc627ca8c900440adae";
      aarch64-linux = "38fd49adcb0cf0e5e06bbb415a76c438c2b94e2a0529a9a78a6e0e25e7979182";
    })
    (rust "oxc_fmt" {
      x86_64-linux = "77e108928cd235ab1fea7a9010b39f18c1ded6d72775e077b6a40399e49d4c7f";
      aarch64-linux = "da81754e13168fdb4b03299788f491c6270dfc150cd35e4f866d353279750f77";
    })
    (rust "oxc_lint" {
      x86_64-linux = "83df88d2ef24ff1d926bd8baf1ea9854d61837b81b0dd6826a1824115a9a98c8";
      aarch64-linux = "2014cdc49b0242434086aad7db2c166603e8feed970cb11af1a5274e787f7cec";
    })
    (rust "oxide_ex" {
      x86_64-linux = "d34149649e1e3f07b7e4fcbeb98fa6fecaef065ff178b736be393baafa518880";
      aarch64-linux = "34bac72fb3cd32cd58ab908dd9e72ff52b91a40630f5739d42c90ec544f61bc1";
    })
    (rust "vize_ex" {
      x86_64-linux = "9aceaac21a5fbb55bc8eea960c49428116156d45892de658a8a71b12785c02ed";
      aarch64-linux = "33823a48673c5480b9abbfc6a98392e4a698f728f80f8f604ab9fb7ba9f18197";
    })
    (native bundlerUrl "Elixir.QuickBEAM.Native-v${bundlerVersion}-${arch}-linux-gnu.so.tar.gz" {
      x86_64-linux = "6a39dc202a28916e79971bcccfd7e2a3263d05f5cc2da3952534c5ffae06a16b";
      aarch64-linux = "a06a3d4d48721700445707e5570ee807ca49d5764f01f28e3a4602b6f6f18f47";
    })
    (native "https://github.com/dashbitco/lazy_html/releases/download/v0.1.17" "lazy_html-nif-2.16-${arch}-linux-gnu-0.1.17.tar.gz" {
      x86_64-linux = "1c410262821bfcc96e5f92c3c68c1af2230396fd3acec670270a1a0b5047ab09";
      aarch64-linux = "2191de7b1763bf5db35339834e07cc515865733918b601448e11123fea7d72cb";
    })
  ];
  nativeEnv = {
    RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH = nativeCache;
    ZIGLER_PRECOMPILED_GLOBAL_CACHE_PATH = nativeCache;
    ELIXIR_MAKE_CACHE_DIR = nativeCache;
  };

  mixFodDeps = pkgs.beam28Packages.fetchMixDeps {
    pname = "yellow-dog-management-asset-deps";
    inherit src version;
    mixEnv = "assets";
    hash = "sha256-gU6yC8h4stlgSAou3mDTI0XgNcpqOvex1sOHiZhQo/8=";
    env = nativeEnv // {LANG = "C.UTF-8";};
    # Warm the locked workspace and the separate QuickBEAM compiler runtime.
    # Exclude the registry metadata cache, which contains timestamps.
    postInstall = ''
      export HOME="$TMPDIR"
      export NPM_EX_CACHE_DIR="$out/.npm_ex"
      mix deps.compile --skip-umbrella-children
      mix npm.ci
      elixir -pa '_build/assets/lib/*/ebin' -e '
        DuskmoonBundler.JS.Runtime.Installer.install!(DuskmoonBundler.Tailwind.Loader.runtime_packages())
      '
      rm -rf "$NPM_EX_CACHE_DIR/packuments"
    '';
  };
in
  pkgs.beam28Packages.mixRelease {
    pname = "yellow-dog-management-assets";
    inherit src version mixFodDeps;
    mixEnv = "assets";
    env = nativeEnv;
    installPhase = ''
      export NPM_EX_CACHE_DIR="$MIX_DEPS_PATH/.npm_ex"
      mix assets.deploy
      mkdir -p "$out"
      cp apps/yellow_dog_management/priv/static/{management-live.js,management.css} "$out/"
    '';
    dontFixup = true;
    passthru = {inherit mixFodDeps nativeCache;};
  }
