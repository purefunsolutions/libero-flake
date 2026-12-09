# SPDX-FileCopyrightText: 2026 Mika Tammi
# SPDX-License-Identifier: MIT
#
# The package set every perSystem module sees as `pkgs`: nixpkgs with this
# flake's overlay and the fixes below, and the Microchip packages and
# downloads allowed although unfree. The names of those are lib.unfreeNames,
# for users' allowUnfreePredicate too.
{
  inputs,
  self,
  ...
}: let
  # Our unfree packages, and the downloads they're built from: requireFile
  # marks those unfree too. A version bump that misses a name here fails
  # `nix flake check`, which evaluates the runners.
  unfreeNames = [
    "libero"
    "libero-unwrapped"
    "libero-license-daemons"
    "libero-megavault"
    "libero-modelsim"
    "libero-questasim"
    "libero_soc_2026.1_offline_lin.zip"
    "Linux_Licensing_Daemon_11.19.6.0_64-bit.tar.gz"
  ];

  # Fixes to nixpkgs for this flake's own packages and checks. Not part of
  # overlays.default: the NixOS modules use the user's nixpkgs and its
  # policy.
  nixpkgsFixes = final: prev: {
    # Libero's FHS environment needs gtk2, for Synplify Pro's confpro_gui.
    # nixpkgs marks it broken only because GTK 2 is end of life and due for
    # removal before 27.05; it still builds.
    gtk2 = prev.gtk2.overrideAttrs (old: {
      meta =
        old.meta
        // {
          problems = removeAttrs (old.meta.problems or {}) ["broken"];
        };
    });

    # nixos-26.11's verible (Bazel 9) doesn't build on macOS: Bazel's
    # sandbox-exec is refused (sandbox_apply: Operation not permitted), and
    # in its portable sandbox the test runner crashes now and then. Build
    # without both, and with nixpkgs master's fix for Nix's own sandbox
    # (NixOS/nixpkgs#592633). cache.nixos.org has no macOS build of 26.11's
    # verible, so Macs compile it either way.
    verible =
      if final.stdenv.hostPlatform.isDarwin
      then
        prev.verible.override {
          buildBazelPackage = args:
            final.buildBazelPackage (args
              // {
                buildAttrs =
                  args.buildAttrs
                  // {
                    preBuild = ''
                      patchShebangs $bazelUserRoot/vendor_dir/rules_cc*/cc/private/toolchain/generate_system_module_map.sh
                    '';
                    bazelBuildFlags = args.bazelBuildFlags ++ ["--spawn_strategy=processwrapper-sandbox"];
                    bazelTestTargets = [];
                  };
              });
        }
      else prev.verible;

    # Clash 1.10 as nixpkgs' haskell-updates has it, or will:
    # - checked-literals, which clash-prelude needs, unbroken
    #   (NixOS/nixpkgs#598303). nixos-26.11 still marks it broken, after a
    #   Hydra failure of an older version.
    # - The tests of checked-literals, clash-prelude (NixOS/nixpkgs#598541)
    #   and ghc-typelits-extra (NixOS/nixpkgs#598411), which nixpkgs skips:
    #   they load the package as a GHC plugin from its in-place package
    #   database, nixpkgs' fix for ghc-typelits-natnormalise.
    # - Upstream's fix for a compile-time loop in ghc-typelits-natnormalise
    #   (NixOS/nixpkgs#598403).
    # Each applies only while nixpkgs lacks it.
    haskell =
      prev.haskell
      // {
        packageOverrides =
          final.lib.composeExtensions
          (prev.haskell.packageOverrides or (_: _: {}))
          (_: hprev: let
            inherit (final.haskell.lib.compose) appendPatch overrideCabal;
            withTests = overrideCabal (drv: {
              broken = false;
              doCheck = true;
              preCheck =
                (drv.preCheck or "")
                + ''
                  export NIX_GHC_PACKAGE_PATH_FOR_TEST=$PWD/dist/package.conf.inplace/:$packageConfDir:
                '';
            });
            untested = drv: drv.meta.broken or false || !drv.doCheck;
            loopFix = final.fetchpatch {
              url = "https://github.com/clash-lang/ghc-typelits-natnormalise/commit/3564bafcf9265ed8b4b41a5ea46cf1b0a126d13a.patch";
              hash = "sha256-5BDh1ri2eNSmnrzhUgMifiaMzzACyaMvIBc6fJ9UuzY=";
            };
            natnormalise = hprev.ghc-typelits-natnormalise;
          in
            final.lib.genAttrs ["checked-literals" "clash-prelude" "ghc-typelits-extra"] (
              name:
                if untested hprev.${name}
                then withTests hprev.${name}
                else hprev.${name}
            )
            // {
              ghc-typelits-natnormalise =
                if builtins.elem loopFix.name (map (p: p.name or "") (natnormalise.patches or []))
                then natnormalise
                else appendPatch loopFix natnormalise;
            });
      };
  };
in {
  flake.lib = {inherit unfreeNames;};

  perSystem = {
    system,
    pkgs,
    lib,
    ...
  }: {
    _module.args.pkgs = import inputs.nixpkgs {
      inherit system;
      overlays = [
        self.overlays.default
        nixpkgsFixes
      ];
      config.allowUnfreePredicate = pkg:
        builtins.elem (inputs.nixpkgs.lib.getName pkg) unfreeNames;
    };

    # Hydra builds no gtk2 while nixpkgs marks it broken; as a check it
    # reaches the runners' cache, for the microchip job.
    checks = lib.optionalAttrs (lib.meta.availableOn pkgs.stdenv.hostPlatform pkgs.libero) {
      inherit (pkgs) gtk2;
    };
  };
}
