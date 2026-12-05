# SPDX-FileCopyrightText: 2026 Mika Tammi
# SPDX-License-Identifier: MIT
#
# The package set every perSystem module sees as `pkgs`: nixpkgs with this
# flake's overlay and the fixes below, and the Microchip packages and
# downloads allowed although unfree.
{
  inputs,
  self,
  ...
}: let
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

    # Clash 1.10's clash-prelude needs checked-literals, which nixos-26.11
    # still marks broken after a Hydra failure of an older version. Its
    # tests load it as a GHC plugin and need the in-place package database,
    # the same fix nixpkgs has for ghc-typelits-natnormalise. Only while
    # nixpkgs still marks it broken.
    haskell =
      prev.haskell
      // {
        packageOverrides =
          final.lib.composeExtensions
          (prev.haskell.packageOverrides or (_: _: {}))
          (_: hprev: {
            checked-literals =
              if hprev.checked-literals.meta.broken or false
              then
                final.haskell.lib.compose.overrideCabal (drv: {
                  broken = false;
                  preCheck =
                    (drv.preCheck or "")
                    + ''
                      export NIX_GHC_PACKAGE_PATH_FOR_TEST=$PWD/dist/package.conf.inplace/:$packageConfDir:
                    '';
                })
                hprev.checked-literals
              else hprev.checked-literals;
          });
      };
  };
in {
  perSystem = {system, ...}: {
    _module.args.pkgs = import inputs.nixpkgs {
      inherit system;
      overlays = [
        self.overlays.default
        nixpkgsFixes
      ];
      config.allowUnfreePredicate = pkg:
        builtins.elem (inputs.nixpkgs.lib.getName pkg) [
          "libero"
          "libero-unwrapped"
          "libero-license-daemons"
          "libero-megavault"
          "libero-modelsim"
          "libero-questasim"
          # requireFile marks the downloads themselves unfree.
          "libero_soc_2026.1_offline_lin.zip"
          "Linux_Licensing_Daemon_11.19.6.0_64-bit.tar.gz"
        ];
    };
  };
}
