# SPDX-FileCopyrightText: 2026 Mika Tammi
# SPDX-License-Identifier: MIT
#
# libero-report-summary: a runner output directory's resource usage and
# worst setup slack, from Libero's reports, as a Markdown table row or
# JSON (libero_report_summary.py). Its check, passthru.tests.golden, runs
# it on two designs' reports, trimmed to a few paths (tests/), against
# tests/expected.golden.
{
  lib,
  stdenvNoCC,
  python3,
  runCommand,
}: let
  # passthru.tests.golden runs the package itself, so it needs a name
  # for it.
  finalPackage = stdenvNoCC.mkDerivation {
    pname = "libero-report-summary";
    version = "0.1";
    src = ./libero_report_summary.py;
    dontUnpack = true;
    buildInputs = [python3];

    installPhase = ''
      runHook preInstall
      install -Dm755 $src $out/bin/libero-report-summary
      runHook postInstall
    '';

    passthru.tests.golden =
      runCommand "libero-report-summary-golden" {
        nativeBuildInputs = [finalPackage];
      } ''
        cd ${./tests}
        {
          libero-report-summary hello-fpga-mss hello-fpga-nixos-logo
          libero-report-summary --json hello-fpga-mss
          if libero-report-summary nonesuch 2>&1; then echo "nonesuch: no error"; fi
        } >$TMPDIR/got
        diff -u ${./tests/expected.golden} $TMPDIR/got
        touch $out
      '';

    meta = {
      description = "Resource usage and worst setup slack of a Libero build, from its reports";
      license = lib.licenses.mit;
      mainProgram = "libero-report-summary";
      platforms = lib.platforms.all;
    };
  };
in
  finalPackage
