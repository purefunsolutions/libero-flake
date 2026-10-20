# SPDX-FileCopyrightText: 2026 Mika Tammi
# SPDX-License-Identifier: MIT
#
# The NixOS rainbow snowflake turning on the Microchip Hello FPGA kit's LCD
# (SmartFusion 2 M2S010-1VFG256), 81 frames a second. The official SVG, from
# NixOS/nixos-artwork at build time -> integer edge, gradient and column
# functions (flake-geometry.py) -> a Clash renderer, rotation unit and LCD
# sequencer -> Verilog -> Libero bundle. nixos_logo.v wraps the Clash module
# with the on-chip oscillator and the power-on reset.
#
# passthru.tests.frame simulates the Clash module and checks the frames it
# writes against the SVG, turned by the same angles (FrameTest.hs).
{
  lib,
  fetchurl,
  runCommand,
  writeText,
  haskellPackages,
  librsvg,
  netpbm,
  python3,
  mkLiberoProject,
}: let
  # The logo by Simon Frankau and Tim Cuthbertson, CC BY 4.0; its rainbow
  # variant, from the commit that added it.
  svg = fetchurl {
    url = "https://raw.githubusercontent.com/NixOS/nixos-artwork/a1dc097cbb3407233ed731eef3d4daa3b7e2d121/logo/nix-snowflake-rainbow.svg";
    hash = "sha256-gMeJgiSSA5hFwtW3njZQAd4OHji6kbRCJKVoN6zsRbY=";
  };

  # The panel's 480x320 pixels, and where the SVG's square page goes on
  # them: 318 pixels wide at (81, 1), which centres the snowflake, 318 by
  # 276 pixels, on the screen. It turns about the screen's centre, which it
  # reaches 159.27 pixels from: it fits the screen's height at every angle.
  # The generator and the reference renderings all take these.
  screen = {
    width = 480;
    height = 320;
  };
  page = {
    left = 81;
    top = 1;
    size = 318;
  };
  placement = lib.escapeShellArgs [
    "--width"
    screen.width
    "--height"
    screen.height
    "--left"
    page.left
    "--top"
    page.top
    "--size"
    page.size
  ];

  # The check turns the logo by 293/1024 of a turn a frame, and looks at the
  # first four frames: one in each quarter of the sine table.
  angleStep = 293;
  frames = 4;

  geometry =
    runCommand "hello-fpga-nixos-logo-geometry" {
      nativeBuildInputs = [python3];
    } ''
      mkdir $out
      python3 ${./flake-geometry.py} ${svg} ${placement} >$out/Geometry.hs
    '';

  clash = haskellPackages.ghcWithPackages (ps: [
    ps.clash-ghc
    ps.clash-prelude
  ]);

  sources = ''
    export HOME=$TMPDIR
    cp ${./NixosLogo.hs} NixosLogo.hs
    cp ${geometry}/Geometry.hs Geometry.hs
  '';

  verilog =
    runCommand "hello-fpga-nixos-logo-verilog" {
      nativeBuildInputs = [clash];
    } ''
      ${sources}
      clash --verilog NixosLogo.hs
      mkdir $out
      cp verilog/NixosLogo.topEntity/*.v $out/
    '';

  # Without antialiasing, as the panel shows it. !important, because some
  # of the paths set shape-rendering in their own style.
  crispEdges = writeText "crisp-edges.css" ''
    * { shape-rendering: crispEdges !important; }
  '';

  frame =
    runCommand "hello-fpga-nixos-logo-frame" {
      nativeBuildInputs = [clash librsvg netpbm python3];
    } ''
      ${sources}
      cp ${./FrameTest.hs} FrameTest.hs
      ghc -O2 -rtsopts -outputdir build -o frame-test FrameTest.hs

      mkdir $out
      for k in $(seq 0 ${toString (frames - 1)}); do
        python3 ${./flake-geometry.py} ${svg} ${placement} \
          --rotate $((k * ${toString angleStep})) >turned.svg
        rsvg-convert --background-color=white --stylesheet=${crispEdges} \
          --page-width=${toString screen.width} --page-height=${toString screen.height} \
          --left=${toString page.left} --top=${toString page.top} \
          --width=${toString page.size} --height=${toString page.size} \
          turned.svg -o $out/reference-$k.png
        pngtopam $out/reference-$k.png >reference-$k.ppm
      done

      ./frame-test ${toString angleStep} . \
        $(for k in $(seq 0 ${toString (frames - 1)}); do echo reference-$k.ppm; done) \
        +RTS -M1g

      for k in $(seq 0 ${toString (frames - 1)}); do
        pnmtopng frame-$k.ppm >$out/frame-$k.png
        pnmtopng diff-$k.ppm >$out/diff-$k.png
      done
    '';

  bundle = mkLiberoProject {
    pname = "hello-fpga-nixos-logo";
    # The kit's device, as in hello-fpga-blinky.
    device = {
      family = "SmartFusion2";
      die = "M2S010";
      package = "256 VF";
      speed = "-1";
      dieVoltage = "1.2";
      partRange = "COM";
    };
    top = "nixos_logo";
    hdl = [verilog ./nixos_logo.v];
    ioConstraints = [./nixos_logo.pdc];
    timingConstraints = [./nixos_logo.sdc];
  };
in
  bundle.overrideAttrs (old: {
    passthru =
      old.passthru
      // {
        tests = old.passthru.tests // {inherit frame;};
      };
  })
