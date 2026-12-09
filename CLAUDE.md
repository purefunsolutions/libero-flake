<!--
SPDX-FileCopyrightText: 2026 Mika Tammi
SPDX-License-Identifier: MIT
-->

# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working
with code in this repository.

## Project overview

Nix flake for the Microchip Libero SoC FPGA toolchain, published as open
source. It is generic: it provides packages and NixOS modules, never
deployment decisions. The first board is the Microchip Hello FPGA kit
(SmartFusion 2 M2S010), designed in Clash.

## Commands

```sh
nix fmt
nix flake check --all-systems --no-update-lock-file
```

`nix flake check` evaluates every system but builds only the current
system's checks. The per-commit gate builds them for all systems. On the
development Mac (aarch64-darwin) the Linux ones go to its remote builder:

```sh
nix flake check --all-systems --no-update-lock-file &&
  for s in x86_64-linux aarch64-linux aarch64-darwin; do
    nix build --no-link --impure --expr \
      "builtins.attrValues (builtins.getFlake \"git+file://$PWD\").checks.$s"
  done
```

## Architecture

- `flake.nix`: flake-parts, systems x86_64-linux, aarch64-linux and
  aarch64-darwin.
- `.gitlab-ci.yml`: GitLab CI on x86_64-linux runners.
  - `checks` runs `nix flake check --all-systems`.
  - `aarch64-darwin` and `aarch64-linux` build those systems' checks,
    packages, dev shell and formatter on the runners' builders for them
    (macOS, aarch64-linux), from lists the flake gives. What they build
    goes into the runners' cache, which Macs substitute from.
  - `microchip`, when the CI variable `MICROCHIP_MIRROR` names a private
    mirror of Microchip's downloads, builds the Microchip packages and
    the designs' runners. It fetches the downloads with Nix's built-in
    fetcher, which reads the mirror's credentials from Nix's netrc file,
    into the store paths `requireFile` expects; the packages build as they
    are. One at a time, they need about 70 GB of disk at the most. Nothing
    it builds goes into the runners' binary cache (no post-build hook): its
    paths of tens of GB are too big for it, and an Attic server on a 4 GB VM
    ran out of memory serving the 19 GB installer. It substitutes from that
    cache, though. Before the Microchip packages it builds the free ones it
    needs in one parallel build that does push to the cache: the designs'
    bundles with their Clash closure, `flash-hello-fpga`, and gtk2 (as
    `checks.gtk2`). cache.nixos.org has neither Clash nor gtk2 for us (see
    `nixpkgs.nix`'s fixes), so the next run downloads them.
  - `publish-github`, on master once those passed, pushes master to
    `github.com/purefunsolutions/libero-flake` with the deploy key in the
    masked, protected variable `GITHUB_DEPLOY_KEY_B64`.
- `docs/`: screenshots for the README (QuestaSim's and ModelSim's GUIs
  under Sway, taken with `grim`). Run `nix run .#optimize-screenshots -- docs/<new>.png` on
  new ones before committing them: GUI screenshots lose two thirds of their
  size to 256 colours without dithering (PSNR 50 dB and more, nothing to
  see) and oxipng with Zopfli. More Zopfli iterations don't pay: 255 took
  8 minutes per image for 0.2 % less than the default 15 in 15 s.
  The photo `setup.jpg` is a quality-90 JPEG re-encoded with jpegli
  (`cjpegli -d 0.7`, then `jpegtran -copy none -optimize -progressive`):
  9 % smaller, ssimulacra2 90.6 against the original's pixels (90 and
  more is visually lossless), no metadata. Lossless recompression alone
  saved 4 %; guetzli and mozjpeg needed more bytes for a score of 90.
  The pictures of the LCD drawing the NixOS logo are CC-BY-4.0 like the
  logo (`REUSE.toml`). `nixos-logo.jpg` is Mika's photo, cropped to the
  kit with the webcam in the corner and encoded with `cjpegli -q 85`
  (69 kB; jpegli's output is already optimized and progressive, and
  `jpegtran` only made it bigger).
  `nixos-logo-webcam.jpg` is a webcam frame cropped losslessly with
  `jpegtran -copy none -optimize -progressive -crop`.
- `nix/`: flake-parts modules. `treefmt.nix` (formatters, `checks.treefmt`),
  `checks.nix` (`reuse lint`) and `nixpkgs.nix` (the `pkgs` every perSystem
  module sees: nixpkgs plus our overlay, and fixes to nixos-26.11 that stay
  out of `overlays.default`, whose users keep their own nixpkgs and its
  policy):
  - Clash 1.10 as nixpkgs' haskell-updates has it, or will; each fix
    applies only while nixos-26.11 lacks it. `checked-literals`, which
    `clash-prelude` needs, is unbroken (NixOS/nixpkgs#598303): nixos-26.11
    marks it broken after a Hydra failure of an older version, so Hydra
    builds no Clash for it. Its tests run, and so do those of
    `clash-prelude` (NixOS/nixpkgs#598541) and `ghc-typelits-extra`
    (NixOS/nixpkgs#598411), which nixpkgs skips: they load the package as
    a GHC plugin from its in-place package database, nixpkgs' fix for
    `ghc-typelits-natnormalise`. That one gets upstream's fix for a
    compile-time loop (NixOS/nixpkgs#598403). So every package of the
    Clash closure runs its tests; `clash-lib`, `clash-ghc` and the other
    plugins already do in nixpkgs.
  - `gtk2`, which nixpkgs marks for removal before 27.05 and so refuses.
    Libero's FHS environment has it for the wxWidgets 2.8 libraries Libero
    bundles, which only Synplify Pro's `confpro_gui` loads; QuestaSim and
    ModelSim use no GTK at all. Once nixpkgs removes it, keep a copy of its
    package in `pkgs/`. Hydra doesn't build marked packages, so on
    x86_64-linux it is a check, `checks.gtk2`, and thereby in the runners'
    cache.
  - verible on macOS, built with Bazel 9: Bazel's `sandbox-exec` is
    refused (`sandbox_apply: Operation not permitted`), and in its portable
    `processwrapper-sandbox` the test runner's `generate-xml.sh` crashes
    now and then. It builds there without its tests, and with nixpkgs
    master's fix for Nix's own sandbox (NixOS/nixpkgs#592633), in 90 s;
    cache.nixos.org has no macOS build of 26.11's verible.
  - requireFile marks the downloads unfree, so the unfree list names the
    installer and the daemons' tarball as well. The list is exported as
    `lib.unfreeNames`, for users' `allowUnfreePredicate`. A version bump
    that misses a name there fails `nix flake check`, which evaluates the
    runners.
- `pkgs/flake-module.nix`: our packages, `pkgs/<name>/package.nix`,
  exported as `overlays.default` and as `packages` filtered with
  `lib.meta.availableOn`. Free packages are checks, and so are all
  packages' `passthru.tests` (named `<package>-<test>`). Unfree packages
  are not built by the checks, because they need the Microchip downloads.
  Tools for working on this repository (`tools`) are `packages` only,
  neither in the overlay nor checks.
- `pkgs/optimize-screenshots`: shrinks PNG screenshots in place, for
  `docs/`. Its build tests it in `postCheck`, after shellcheck, on images
  drawn for the purpose; no flake check builds it.
- `pkgs/hello-fpga-cli`: host CLI for the Hello FPGA kit's PIC32
  programmer (DirectC `.dat` files over the kit's USB serial port). Upstream
  has no license, so the package has no `meta.license`.
- `pkgs/hello-fpga-udev-rules`: udev rules for the kit's MCP2221A USB
  bridge (04d8:00dd, Microchip's default ID and descriptors, no serial
  number, so they match any MCP2221A): ModemManager ignores it (its AT
  probing would upset the PIC32's stateful protocol), `uaccess`, and
  `/dev/hello-fpga`. Numbered 70 because `uaccess` only works before
  `73-seat-late.rules`. Checked with `udevadm verify`. On the real kit,
  `udevadm test` with the rules as an `--extra-rules-dir` showed the
  symlink, the tag and the property.
- `nixos-modules/hello-fpga.nix`: `hardware.hello-fpga` installs them
  through `services.udev.packages`. `services.udev.extraRules` would land
  in `99-local.rules`, too late for `uaccess`.
- `pkgs/flash-hello-fpga`: wraps `hello-fpga program`. It finds the kit's
  port by USB ID with pyserial, on Linux and macOS alike, and the `.dat`
  file: the argument, the only one in a directory, or the only one in
  `./out/*/`, where the runners put theirs. Its test covers the `.dat`
  search and the `hello-fpga` call with a stub; finding the port needs a
  kit and was tested by hand.
- `pkgs/flexlm-license-rewrite`: rewrites the user-editable lines of a
  FlexLM license (SERVER host and port, VENDOR/DAEMON path and port) and
  copies the signed FEATURE/INCREMENT lines unchanged, so a license
  server can use the license exactly as Microchip emailed it. Tested on a
  synthetic license under `tests/`; never commit a real license.
- `pkgs/libero-project`: `mkLiberoProject`, a function in the overlay. It
  turns HDL and constraints into a bundle:
  - `hdl/` and `constraints/{io,fp,timing}/`;
  - `tcl/build.tcl`, the generic flow. Run it from an empty directory; the
    project goes to `./project` and the programming files to `./export`;
  - `tcl/family/<family>.tcl`, which provides `export_programming`;
  - `tcl/params.tcl`, generated, with every value restricted to a safe
    character set;
  - IP cores (`cores`), configured with `create_and_configure_core` and
    `generate_component` right after `new_project`, from the vault at
    `LIBERO_VAULT`. After `set_root`, `derive_constraints_sdc` writes
    `constraint/<root>_derived_constraints.sdc` (clocks of oscillators and
    CCC outputs), which goes wherever the SDC files go. Verified on the
    kit with a CCC making 200 MHz from the on-chip oscillator: SmartTime
    analysed the derived clock and met it with 2.9 ns of slack;
  - SmartFusion 2's MSS (`mss`) as a component of its own, without the
    System Builder (see SmartFusion 2 MSS below), after the cores:
    `create_and_configure_core` of `Actel:SmartFusion2MSS:MSS:1.1.500`
    with empty parameters, then `mss_disable_instance`,
    `mss_enable_instance`, `mss_configure_instance` and
    `mss_save_instance_config` per instance, `mss_configure_envm` and
    `generate_component`, in the order of Libero's own Tcl export of an
    MSS component. The instances are those of the core's design in the
    vault (`mssInstances`). Checked: known instances, none both disabled
    and enabled or disabled and configured, and not the name `mss`, which
    Libero refuses in any case. One MSS per project, Libero's limit;
  - eNVM clients (`mss.envmClients`): their files go to `envm/`, and
    `build.tcl` writes the eNVM's configuration, `project/envm.cfg`, in
    the shape Libero writes it back: an `nvm_set_data_storage_client` per
    file, `-base_address` in bytes and decimal (Libero reads `{0x100}` as
    0, silently), locked there. Checked: page-aligned (128 bytes), no
    overlaps, the formats of Libero's help on `nvm_update_storage_client`
    (only INTELHEX tried). With clients, `programmingComponents` defaults
    to FABRIC and ENVM, which SmartFusion 2's trusted facility files take;
    ENVM needs clients;
  - simulations of designs with an MSS: its model runs the Cortex-M3's bus
    functional model even with the M3 in reset, and the do file first
    compiles its script, `test.bfm`, whose `user.bfm` calls
    `subsystem_init`. Libero appends that procedure to an existing
    `subsystem.bfm` (the System Builder writes one), but leaves a new one
    empty, and the compilation fails; `simulate` seeds one;
  - the tools' settings (`toolParams`: `{ TOOL = { KEY = VALUE; }; }` for
    SYNTHESIZE, PLACEROUTE, VERIFYTIMING and GENERATEPROGRAMMINGDATA):
    `configure_tool -name TOOL` with a `-params KEY:VALUE` each, after the
    constraints are organized and before any tool runs, so simulations
    after synthesis or layout get them too. Libero's help names the
    parameters ("Tcl Commands", each tool's `configure_tool` section).
    PLACEROUTE's `EFFORT_LEVEL`, high-effort layout, is off by default.
    Checked: known tools, keys and values as the cores' parameters; Libero
    refuses keys it doesn't know (`configure_tool` fails, before any tool
    runs);
  - testbenches (`testbenches`: a list of `{ name, hdl, top, ... }`, the
    first the runner's default; files in `testbench/<name>/`). When
    `LIBERO_SIMULATE` names a stage, only the one `LIBERO_TESTBENCH`
    names is imported, as stimulus, so testbenches may share file and
    module names (Clash's are all `testBench`). `simulate` adds a
    simulation tool profile for the runner's simulator (`add_profile`)
    and runs `SIM_PRESYNTH`, `SIM_POSTSYNTH` or `SIM_POSTLAYOUT`; Libero
    runs synthesis and place and route first by itself. Running a script,
    Libero runs simulators in batch mode even with `-batch FALSE`; for the
    GUI it simulates for `0ns` (compile and load), and `gui_do` turns its
    `run.do` into `gui.do` (`-onfinish stop`, the testbench's waves, its
    time, no `onerror`/`onbreak`/`exit`), which the runner runs with
    `vsim -gui` in Libero's FHS environment (`LIBERO_FHS`). The generated
    `run.do` compiles with `vlog -sv` (so `$error` works in `.v` files),
    loads `-L SmartFusion2` before the design's library (library models
    beat the design's black-box stubs) and runs `-sim_runtime`, `-all`
    until `$finish`. Libero's VCD option dumps the whole design (8.8 GB
    and 10 minutes for the blinky's 1.3 s), and its batch do file ignores
    "included" do files, so `vcd.do` (the testbench's own signals, or
    `-r /*`) goes in as `vsim -do vcd.do` through `-add_vsim_options`, and
    only on request: Clash's testbench of the PLL core has its clock and
    cycle counter as its own signals, 24 GB for 0.67 s; 32-bit ModelSim
    fails near 2 GiB;
  - test: a dry run with `tests/libero-stub.tcl` stubbing every Libero
    command: building, each testbench before synthesis, and the first at
    the other stages. The example project's transcript (two testbenches)
    is compared against `tests/example.golden`; when the flow changes,
    regenerate it and review the diff;
  - test: Yosys synthesis. `synth_sf2` maps to CFG LUTs, SLE flip-flops,
    ARI1 carry chains and IO/clock buffers. It infers no LSRAM, µSRAM or
    math blocks, and there is no open place and route for these families.
    Not for designs with IP cores or an MSS, whose HDL only Libero
    generates. Yosys is an experiment here: it never steers a design;
- `pkgs/libero-project/runner.sh`: `passthru.runner` of every bundle,
  built purely by Nix and run with `nix run`. Libero needs the network for
  its license, so it never runs inside a Nix build (no impure derivations,
  no `__noChroot`). The runner:
  - needs `LM_LICENSE_FILE` (exit 3 without it), and refuses an existing
    output directory unless `--force` (exit 2);
  - runs Libero in a scratch copy of the bundle with its own `HOME` and
    `XDG_*` directories;
  - gives Libero a writable copy of the IP core vault, made of real
    directories with symlinks to the store's files (`cp -rs`, then
    `chmod -R u+w`): Libero writes into the vault, the store is read-only;
  - takes a host-local `flock`, because the free license has one seat;
  - retries with backoff while the seat is busy (FlexLM -4) or the server
    is unreachable (-15, -96, -97). Any other license error exits 4, and
    a build failure exits 1. Both keep the work directory;
  - moves the exports, reports, logs and `manifest.txt` into place
    atomically, and only after every format in `exports` was written;
  - with `--simulate[=STAGE]` (`--testbench`, `--simulator`, `--gui`,
    `--vcd`, `--vcd-all`) simulates instead, into
    `out/<design>-<testbench>-<stage>-<simulator>`, with the simulators of
    `mkLiberoProject`'s scope (only for designs with testbenches, which
    then pull in both). It sets `SALT_LICENSE_SERVER` from
    `LM_LICENSE_FILE`, and for the GUI keeps `XAUTHORITY` across its own
    `HOME`. It keeps the outputs (simulator log
    `<testbench>_<stage>_simulation.log`, VCD, do files; Libero's log if
    it wrote one) of failing testbenches too, and exits 5 for them:
    `** Error`/`** Fatal` in the log, or Clash's Verilog `outputVerifier`
    line (`$display` and `$finish`, which the simulator doesn't count; its
    VHDL uses `assert`);
  - with `--update-envm WORK`, for designs with eNVM clients, works in the
    work directory of a build kept with `--keep-work`: it replaces the
    bundle's copy there with the design's, and `build.tcl`
    (`LIBERO_UPDATE_ENVM`) opens the kept project, runs `UPDATE_ENVM` with
    an `nvm_update_storage_client` per client and exports the programming
    files again. A finished build leaves `design.sha256` in its work
    directory, a digest of the bundle without `envm/`; an update needs it
    to match, so nothing but the eNVM files' contents may change (exit 2
    otherwise). `hello-fpga-mss`: 53 s instead of five minutes, the
    fabric's digest unchanged and the eNVM's new. On the kit, LED1 lights
    with another seed's content, and LED3 with a wrong hash;
  - is tested with `tests/libero-stub.sh` standing in for `libero`, and is
    null until a `libero` package is in scope.
- `pkgs/libero-report-summary`: a runner output directory's resources
  (`reports/<top>_compile_netlist_resources.rpt`: 4LUT, DFF, RAM1K18,
  RAM64x18, MACC, the interface logic's 4LUTs) and SmartTime's worst setup
  slack per clock (`reports/max_report.json`, `Check Type` Setup), as a
  Markdown row or JSON; the design's name from `manifest.txt`'s bundle.
  Python, no Libero needed; in the overlay. Its check `golden` runs it on
  two designs' reports, trimmed to a few paths, in a shuffled order.

## Libero

- `pkgs/libero/sources.nix`: the offline installer (`requireFile`), pinned
  to the sha256 Microchip publishes.
- `pkgs/libero/unwrapped.nix`: the zip holds the vendor's Qt installer
  and one 7z archive per component. The `Libero_SoC` archive is the
  finished installation tree (it includes FlashPro Express), so it is
  extracted with `7z`; no installer runs. `adm/verinfo`, which the launch
  scripts look for, ships in the archive.
- `pkgs/libero/megavault.nix`: `libero-megavault`, the IP cores from the
  installer's MegaVault archive, every public core as of the release
  (5.8 GB). Its `doc` output has the cores' documentation (about
  250 MB), which the core configurators otherwise link to on the web.
  `download_core` from Microchip's web catalog failed here, and the vault
  holds only some versions (FCCC 2.0.100, 2.0.200 and 2.0.201, not the
  catalog's 2.0.204).
  Libero unpacks a core's further packages (`pkg/*.zip` into `fs/p<N>f0`,
  with a marker file `p<N>`) into the vault the first time a design uses
  the core, so it needs a writable vault.
- `pkgs/libero/simulator.nix`: `libero-questasim` (QuestaSim ME 2025.3,
  64-bit, 7.2 GB) and `libero-modelsim` (ModelSim ME Pro 2025.3, 32-bit,
  0.75 GB), each extracted on its own from the `Libero_SoC` archive in a
  minute or two. They read their license only from
  `SALT_LICENSE_SERVER` (features `Microchipqsim*`, `microsemimsim` and
  `actelmsim*`, each served by both saltd and mgcld, one seat).
  QuestaSim's `bin/` are links to `vco`, which picks
  `linux_x86_64/`; `vco` doesn't know ModelSim's `linuxacoem/`, so its
  binaries run directly. `passthru.bin`, `passthru.profileTool` (Libero's
  name: "QuestaSim ME", "ModelSim Pro Edition").
- `pkgs/libero/package.nix`: buildFHSEnv with the 74 system libraries
  Libero doesn't bundle (from a scan of the ELF dependencies; the binaries
  use the standard loader, no LSB shim), and those the simulators need,
  found the same way: QuestaSim's Tk GUI needs libXft, its libgd libXpm
  and its gdb ncurses 5; all of ModelSim is 32-bit, hence X11, Xft and
  fontconfig in `multiPkgs`. Their remaining unmet dependencies belong to tools a
  simulation doesn't run (QuestaSim's Qt Visualizer, ModelSim's
  regression database). The launch scripts call
  `/usr/bin/ls`, look for libX11 in `/usr/lib` and set
  `LC_ALL=en_US.UTF-8`. Two bundled `libboost_wave` builds want a
  `libboost_chrono` Microchip doesn't ship; nothing seems to load them.
- Libero runs headless in batch mode (`libero SCRIPT:x.tcl`), without a
  display or `QT_QPA_PLATFORM`.
- Each MACC Libero uses reserves 36 LUTs and 36 flip-flops of interface
  logic, which its resource report counts with the fabric's.
- Clash inlines a design into one module, so Synplify's per-module report
  (`reports/*_fpga_mapper_hier_area_report.xml`) shows only the top.
  `{-# NOINLINE f #-}` on functions makes Clash emit them as modules, and
  the report then breaks the LUTs down by function.
- Libero 2026.1's `g4probe` once crashed (an uncaught `DebugFileStatus`,
  core dumped) while generating a design's programming data; running the
  same design again passed.
- Its default tool profiles name Synplify Pro, QuestaSim and Identify by
  their bare executable names (`synplify_pro`, `vsim`,
  `identify_debugger`); `Designer/data/install.def` leaves their
  locations empty. The wrappers put `Synplify_Pro/bin` on `PATH`, and the
  simulators given as `simulators`; Identify (`withIdentify`) is untested
  and would need the same.
- A few tools are 32-bit, hence `multiArch`: `Designer/am/exe/zcat`, which
  `cdlver` runs while generating the programming data, and the FlashPro
  tools in `Designer/binfp`. Their GUI libraries (Qt 4, Motif) are not in
  the environment.
- On distributions the launch script doesn't know, it adds the bundled
  RHEL `libstdc++` (`Designer/lib64/rhel`) to the library path and prints
  an unsupported-OS warning. It reads `/etc/issue` and
  `/etc/redhat-release` without checking that they exist; the FHS
  environment has empty ones. Without them `cat` complained on stderr, and
  Tcl's `exec` takes any stderr output for a failure: the simulation of a
  design with an MSS stopped at its do file's `exec bfmtovec`. Empty, they
  change none of the script's decisions.
- The launch scripts set `ACTEL_SW_DIR`, the `Designer` directory, for the
  tools Libero starts, unless it is set already. The FHS environment sets
  the same, for what runs there without Libero: the runner's GUI
  simulation of a design with an MSS sources `CM3_compile_bfm.tcl`, which
  runs `$ACTEL_SW_DIR/bin64/bfmtovec`, and stopped there without it.
- `nixos-modules/libero.nix`: `programs.libero` installs the package and
  sets `LM_LICENSE_FILE`, `SNPSLMD_LICENSE_FILE`,
  `SYNPLCTYD_LICENSE_FILE` and the simulators' `SALT_LICENSE_SERVER` as
  session variables. Checked with a stub package by
  `nixos-modules/tests/libero.nix`.

## License server

- `pkgs/libero-license-daemons`: Microchip's FlexLM 11.19 daemons
  (`requireFile`; the download needs a Microchip account). The binaries
  use the standard glibc loader, not the LSB one, and are patched with
  `autoPatchelfHook`; the patched vendor daemons run normally, without
  tamper complaints. `passthru.daemonDir` and `passthru.daemons` describe
  the vendor daemons. Nothing built from them may be published (no public
  binary caches): every user downloads the Microchip files themselves.
- lmgrd wants `/usr/tmp/.flexlm` for its lock files.
- lmgrd and the vendor daemons exit with `Not a valid server hostname`
  unless the SERVER line names their host. An IP address only counts when
  the host name resolves to it, which on NixOS it doesn't (127.0.0.2).
  `FLEXLM_ANYHOSTNAME=1` skips the check (verified with 11.19.6).
- `nixos-modules/libero-license.nix`: `services.libero-license`.
  - The license is a systemd credential (`LoadCredential`) from
    `licenseFile`, a `types.externalPath`, so it can never be a store path.
  - `preStart` runs `flexlm-license-rewrite` into `$RUNTIME_DIRECTORY`;
    lmgrd runs with `-z` (foreground, logs in the journal) as the static
    user `libero-license`.
  - Fully hardened unit, except `PrivateNetwork`: the host ID is a physical
    NIC's MAC. `/usr/tmp` is linked to `/var/tmp` (tmpfiles), which
    `PrivateTmp` makes private.
  - `nixos-modules/tests/libero-license.nix` checks it with stub daemons.
    The real daemons were run under this unit in a NixOS VM test with a
    dummy license; that test needs the download, so it is not a check.

## SmartFusion 2 MSS

The microcontroller subsystem: Cortex-M3, eNVM, eSRAM, the fabric
interfaces (FIC), the DDR controller (MDDR) and the M3's peripherals. Found
with Libero 2026.1, headless:

- `export_component_to_tcl -component <name> -file <f.tcl>` is the
  headless "Export Script File": for an MSS or a System Builder component,
  Tcl that makes it again, every instance or page with every parameter.
  It is where `mss`'s instance and parameter names come from. Exporting a
  System Builder component while it is open closes it: the next `sb_*`
  command fails, "The component 'sb' doesn't exist".
- The System Builder works headlessly too, with
  `create_and_configure_core -core_vlnv {Actel:SystemBuilder:SystemBuilder:1.0.0}`
  and empty parameters, then `open_sb_component`, `sb_configure_page` and
  the other `sb_*` commands, `generate_sb_component` and
  `close_sb_component`. Its pages and their parameters are in
  `Designer/data/aPA4M/sysbld/SmartFusion2/pagelist.xml`. Fabric masters
  go into the subsystem `FIC0_Slave_Subsystem`. `sb_configure_page` checks
  no values: an unknown `SYSCLK_SOURCE` silently falls back to the
  `CLK0_PAD` input; `OSC_50MHZ` is the on-chip oscillator. It can't hold
  the Cortex-M3 in reset while the MSS runs: `FABRIC2M3RESET` (the hidden
  RESET page) only connects M3_RESET_N to CoreResetP, which releases it
  with the MSS. Its SmartDesign can't be edited either: `sd_*` edits pass,
  but `generate_sb_component` undoes them and `generate_component` of it
  aborts Libero (an assertion in `SdengineCore.cpp`). Hence `mss`.
- FIC_0's slave interface (fabric masters into the MSS's memory map):
  AHB-Lite with a two-bit HSIZE and no HBURST or HPROT. The MSS's
  simulation model reads the eNVM in 5 and 9 cycles alternately at
  50 MHz.
- eNVM: the MSS maps it from 0x60000000. Libero's `.efc`
  (`designer/<top>/<top>.efc`) gives a client's address doubled, 0x200 for
  256 bytes; the simulation's `ENVM_init.mem` (`@20`, in 64-bit words)
  and the model's reads at 0x60000100 confirm bytes.
  `run_tool -name UPDATE_ENVM -script <cfg>` with
  `nvm_update_storage_client` changes a client's file without synthesis
  or layout; `export_bitstream_file` then generates the eNVM's programming
  data again (GENERATEPROGRAMMINGDATA in a reopened project didn't). The
  fabric's digest stays the same. The eNVM's digest doesn't change with a
  client's address.
- PLL supply: the resource report shows the project's default "PLL Supply
  Voltage" of 2.5 V, while the MSS CCC's `MPLL_SUPPLY_VOLTAGE` defaults to
  `3_3`. Which the kit has is unverified; it matters once the MSS's PLL
  runs, for the MDDR.
- MDDR (the kit's DDR3 is x8), tried as far as generation, through the
  System Builder: DEVICEFEATURES `USE_MSS_EXTMEM:1`; the EXTMEM page's
  `MSS_DDR_RATE_TYPE` (DDR3), `MSS_DDR_MEMORY_WIDTH` (8),
  `MSS_DDR_MEMORY_ECC`, `MSS_DDR_FROM_FABRIC`, `MSS_DDR_SETTLING_TIME` and
  `MSS_DDR_REGISTER_FILE`; the MDDR page, the MSS's MDDR instance
  (`MSS_MDDR` 1.0.203): `MEMORY_TYPE` (LPDDR, DDR2, DDR3 and variants),
  `MEMORY_WIDTH` (32, 16, 8), `MEMORY_ECC`, `MODE` (`MODE_DDR`,
  `MODE_DDR_AHB0`, `MODE_DDR_AXI64`, ...), the derived `DQ_WIDTH`,
  `DQS_WIDTH`, `DM_WIDTH` and `DQ_ECC_WIDTH`, and about 140 register
  values (`DDRC_*_CR`, `PHY_*_CR`) that the GUI's configurator works out
  from the memory's timing; the CLOCK page's `MDDRCLK_RATIO` and
  `FIC64CLK_RATIO`. Generating it failed: "PA4MSSGEN1: Error generating
  MSS_CCC. DDR/SMC_FIC_CLK must be equal to MDDR_CLK/n where n={3,6,12}"
  (`FIC64CLK_RATIO`), and "The MSS MDDR PHY interface width is different
  in the selected die": `DQ_WIDTH` stayed at 31, the GUI's derived widths
  are not worked out headlessly. The System Builder has the Cortex-M3
  write the MDDR's registers through CoreConfigP (the M3's FIC_2_APB to
  the MSS's MDDR_APB_S) and CoreResetP; with the M3 in reset, the fabric
  would drive MDDR_APB_S itself. `import_component_data -mddr` takes a
  register file (untried).

## Hello FPGA kit

Device: SmartFusion 2 M2S010-1VFG256 (Libero: die M2S010, package
`256 VF`, speed -1, 1.2 V core, COM). Kit schematics:
<https://ww1.microchip.com/downloads/aemdocuments/documents/fpga/ProductDocuments/UserGuides/hello_fpga_kit_schematics.pdf>

| Signal     | Pin     | Bank (VDDI) | Notes (schematic sheet)                      |
| ---------- | ------- | ----------- | -------------------------------------------- |
| CLK_50MHz  | N8      | 4 (3.3 V)   | DSC1001 50 MHz oscillator (4)                |
| LED1_DEBUG | T12     | 4 (3.3 V)   | LD1, lit when driven low (4, 6)              |
| LED2_DEBUG | T13     | 4 (3.3 V)   | LD2, lit when driven low (4, 6)              |
| LED3_DEBUG | G13     | 1 (3.3 V)   | LD3, lit when driven low (4, 6)              |
| PB1_DEBUG  | K1      | 5 (1.5 V)   | SW1, pulled up, low while pressed (6)        |
| PB3_DEBUG  | L1      | 5 (1.5 V)   | SW3, pulled up, low while pressed (6)        |
| FF_SW2     | J2      | 5 (1.5 V)   | SW2, Flash\*Freeze (6)                       |
| UART_TX/RX | H12/H13 | 1 (3.3 V)   | MMUART_1 pads to the PIC32's UART bridge (4) |

Bank supplies are on sheet 7: banks 1 to 4 and 7 at 3.3 V, banks 0 and 5
at 1.5 V. LD4 and LD5 belong to the PIC32.

- SmartFusion 2/IGLOO 2 I/O PDC syntax is
  `set_io <port> -pinname <pin> -fixed yes -iostd <std>`. PolarFire's is
  different (`-port_name`, `-pin_name`, `-io_std`).
- Never invent pins, banks or I/O standards: cite the schematic sheet.
- `hello-fpga-blinky` clocks from the on-chip 25/50 MHz RC oscillator
  (50 MHz at 1.2 V core, about 1 % accurate), as Microchip's demo designs
  for the kit do: `RCOSC_25_50MHZ` -> `RCOSC_25_50MHZ_FAB` -> `CLKINT` in
  `blinky.v`, a Verilog top around the Clash module. The primitives are
  declared there as black boxes (`syn_black_box` for Synplify, which also
  keeps Yosys happy), inside `ifdef SYNTHESIS`, which both define:
  simulations use the SmartFusion 2 library's models of them, and
  Synplify's netlist has empty stubs of them anyway. The SDC constrains
  the oscillator's instance pin.
  The kit's own 50 MHz oscillator X1 (N8) is not used: on one kit it
  stopped driving its output after most power-ups (the pin floated: a
  weak pull-down read low, none read high), and never recovered.
- `blinky_tb.v`, testbench `chip`: the oscillator's model runs at exactly
  50 MHz, rising at multiples of 20 ns, so with SW1 released at 1010 ns
  LED1 lights at 1020 ns + (2^25 - 1) * 20 ns = 671089640 ns. Measured,
  with QuestaSim and ModelSim alike: before synthesis 671089640.0 ns
  (QuestaSim 59 s, ModelSim 45 s: Libero runs only QuestaSim with
  `+acc`), after synthesis the same (8 min, 6 min), routed with the slow
  corner's SDF (`-sdfmax`) 671089649.6 ns, 9.6 ns of clock and output
  delay (29 min, 14 min). A `$fatal` watchdog ends it if LED1 never
  lights; the oscillator never stops.
- Testbench `core`: Clash's, of the core (`testBench` in `Blinky.hs`, as
  in `hello-fpga-blinky-pll`), until LED1 lights at cycle 2^25: 42 s with
  QuestaSim, 25 s with ModelSim, before synthesis only.
- `hello-fpga-blinky-pll`: the counter at 400 MHz (31 bits, LEDs on bits
  28 to 30, same blink rate), clocked by `FCCC_C0`, a CCC configured
  through `cores`: VCO 800 MHz from the on-chip oscillator, divided by 2.
  The clocks come from Libero's derived constraints; the design has no
  SDC. Verified on the kit: SmartTime met 400 MHz with 0.405 ns of setup
  slack at the worst corner, and the webcam measured LED1 toggling every
  0.670 s (0.671 s expected).
- Its testbench is Clash's, of the core: `testBench` in `BlinkyPll.hs`,
  annotated `TestBench 'topEntity`, from the Verilog build's second
  output. `assert` compares the LEDs with a counter of its own every
  cycle, until LED1 lights at cycle 2^28: 5.5 min with QuestaSim, 3.3
  with ModelSim (27 min with a VCD of its own signals, 24 GB). Clash's
  `$finish(0)` prints nothing. Before synthesis only: Synplify keeps the
  core as a module but renames its ports (`counter_i`, `clk`, `SW1_c`).
- `hello-fpga-mss`: the MSS through `mss`, with the Cortex-M3 held in
  reset (M3_RESET_N tied low: the synthesized netlist has the MSS's
  `FAB_M3_RESET_N` at GND). `FCCC_C0`'s GL0, 50 MHz from the on-chip
  oscillator, is the MSS's CLK_BASE (FIC_0 at the same rate) and the
  fabric's clock. A Clash AHB-Lite master (`HelloMss.hs`) on FIC_0 reads
  the eNVM client `data`, 256 words at 0x60000100, over and over, and
  checks each pass: `envm-data.py` writes seeded pseudo-random words and
  their hash as the last one. `package.nix` gives the Clash module the
  client's size and address (`Client`). Libero: 136 LUTs, 74 flip-flops,
  14.9 ns of setup slack at 50 MHz (from the MSS's FIC_0 to the master),
  four and a half minutes. Verified on the kit: LED1 lights, LED2 blinks
  and LED3 stays dark.
- Its testbench `chip` (`hello_mss_tb.v`, the ports only): LED1 lights at
  46,700 ns before synthesis and after it (QuestaSim 45 and 54 s), and
  stays lit for 200 us more, LED3 dark. Routed, LED1 lights at
  46,710.2 ns, but Microchip's models of the CCC's unused configuration
  interface and of the MSS's unused I2C_1 and SPI_1 inputs report 21
  setup and hold violations in the first 0.41 ns, which the runner counts
  as a failure.

### LCD

The LCD board sits on P1 and P2: Leopard Imaging's LI-LCD-IFB-MICRO
(`hello_fpga_lcd_boards_schematics.pdf`) with a 3.5" 320x480 ILI9488
panel. Its IM2..0 = 011 select MIPI DBI Type B with 8 bits. The backlight
runs on its own from 5 V (AL5812); touch is not connected. Pins from sheet
10 and UG0903 ("Pin-Outs of Hello FPGA Expansion Connectors", tables 7
and 8):

| Signal    | Pins               | Bank (VDDI) | Header            |
| --------- | ------------------ | ----------- | ----------------- |
| LCD_D0..3 | G14, K14, K15, K16 | 2 (3.3 V)   | P1-4, 6, 8, 10    |
| LCD_D4..7 | G5, F4, F2, G2     | 7 (3.3 V)   | P1-12, 14, 16, 18 |
| LCD_CS    | H4                 | 7 (3.3 V)   | P1-20             |
| LCD_RS    | L11                | 2 (3.3 V)   | P2-3              |
| LCD_WR    | P13                | 4 (3.3 V)   | P2-5              |
| LCD_RD    | H3                 | 7 (3.3 V)   | P2-7              |
| LCD_RST   | L13                | 2 (3.3 V)   | P2-9              |

- Microchip's demo designs for the kit put LCD_D6 on G2 and LCD_D7 on F2
  (sheet 10 draws P1's pin 18 above pin 16). The pin numbers and UG0903
  are right: verified on the kit, where the swap turns the logo's blue
  green and its purple crimson.
- ILI9488 (datasheet V100): the panel takes the bus on WR's rising edge.
  A write cycle takes at least 40 ns, WR's pulses 15 ns, data setup and
  hold 10 ns. RESX goes low for at least 10 us, then 5 ms pass before any
  command and 120 ms before Sleep Out and after it. COLMOD 0x66: 18 bits
  per pixel as three bytes, the colour on D7..D2; COLMOD 0x55: RGB565 as
  two bytes, R4..R0 G5..G3 then G2..G0 B4..B0 (Figure 110, whose caption's
  "6-5-6" is a typo). MADCTL 0x28 (row/column exchange, BGR) is upright
  landscape on the kit, at either depth; the demos' 0x68 and 0xA8 mirror
  it. RAMWR starts at the window's first pixel every time. The panel's own
  defaults need no power, VCOM or gamma settings. FRMCTR1 (B1h) lists
  refresh rates up to 91.15 Hz (0xD0); on the kit that showed vertical
  bands, which the default 60.76 Hz doesn't.
- The LCD board's connector (FH12A-50S) has no TE pin: frames can't wait
  for the panel's refresh.
- SmartFusion 2 flip-flops have no power-up value, so a design with state
  needs `SYSRESET`'s `POWER_ON_RESET_N`. DEVRST_N (M11, sheet 6: 10k
  pull-up, 1 uF) is a dedicated pad, in the PDC only as
  `set_io DEVRST_N -pinname M11 -DIRECTION INPUT`, the way Libero writes
  it. Synplify and Yosys know SYSRESET and CLKINT; declare neither.
- `hello-fpga-nixos-logo` turns the NixOS rainbow snowflake on the LCD,
  318x276 pixels on white, clockwise about the screen's centre, 1/1024 of a
  turn a frame, 81.36 frames a second (81.34 timed on the kit by LED2,
  over 114 toggles). The SVG (nixos-artwork's
  `nix-snowflake-rainbow.svg`, CC BY 4.0) is fetched at build time; the
  repository holds no artwork.
  - `flake-geometry.py` turns it into `Geometry.hs`. The page is 318 at
    (81, 1): the snowflake reaches 159.27 px from (240, 160), within the
    320x320 window (columns 80..399) at every angle. Every function is a
    gradient at angle 0 in 18 bits (1/16 of its unit: one MACC operand) and
    its value at the centre, which turning doesn't change: the 54 edges and
    the logo's column v in 1/4096 pixel, each lambda's gradient parameter in
    1/65536. Its two segments' bases and slopes are in RGB565 levels
    (shift 26); the bases keep 1/256 of a level and the slopes lose 4 bits,
    so the bits they drop are constant and cost no logic. The widths are
    computed over every angle with the hardware's arithmetic: Signed 22, 19
    and 22 for the values, 14, 11 and 14 for the steps along a row.
  - The lambdas are not exact turned copies of each other (vertices up to
    0.38 px off, two kinds of gradients), so every lambda keeps its own
    functions.
  - Inside test: even-odd along a ray that is vertical in the logo's
    frame. An edge counts when E >= 0 (the pixel is below it) and v lies
    between the columns of its ends, in 1/16 pixel: one comparison per end,
    XORed per edge, so the two edges of an end agree. With a horizontal
    ray, as in the static version, the rounding left up to 14 stray pixels
    away from the edges at some angles: as many as four edges of a lambda
    are within 0.2° of horizontal. Every edge is at least 29.4° from
    vertical (the generator checks 20°).
  - Before each frame, the rotation unit turns the coarse angle's unit
    vector (a 64-entry table of a whole turn) by the fine angle (16-entry
    tables) with the same four products, two MACC pairs, that then turn the
    functions, one a clock. It rounds the steps, and from the rounded steps
    takes the value at the window's first pixel,
    (2 * centre - 319 * (along + down)) >> 1, and the step to the next row,
    down - 319 * along: the stepped values are exactly those of the rounded
    gradient, and its rounding turns the lines about the centre. Its sine
    and cosine are within 1.5 LSB of 1/65536 (a full table: 0.5), and the
    steps within 0.6 of the exact turn; the two 257-entry quarter-wave
    tables this replaced, one for the sine and one for the cosine, took
    about 400 LUTs each.
  - A pixel takes 6 clocks, and the renderer one lambda a clock: each
    function's six lambdas sit in a ring (nine of edges, one of gradient
    parameters, and the column, a ring of one) that turns past one adder.
    So 11 adders step the 61 functions, and the inside test, the choice and
    the clamp exist once. An advance starts six clocks of turning, in
    which the first stage after the rings picks the pixel's lambda; the
    other three (segment, products, colour) move only at advances. The
    sequencer primes the four with four advances, 8 clocks apart. The last
    lambda wins (none overlap); the colour is
    (d * slope + base) >> 26, three MACCs, already in RGB565 levels.
  - The rotation unit runs twice. When it starts, the rings' values are
    cleared with the design's reset, which is synchronous (`orReset` needs
    that). Its first pass puts the values at the first pixel in the rings'
    row steps, one turn as at the end of a row adds them to the cleared
    values, and the second pass loads the steps: so the adders take the
    values in, with no multiplexer in front of every value. Libero on
    variants of the design, with Clash 1.8 (2475 LUTs then): without the
    clear, 2436 LUTs (the clear costs 39); with an asynchronous reset
    instead and the clear in the values' next state, 2571, and 2555 without
    the clear.
  - A register evaluates a `Vec` only to its outer constructor. `ring`
    evaluates the elements too (`foldr seq`); otherwise the simulation
    keeps hundreds of MB of unevaluated sums.
  - The sequencer writes 3 clocks per byte, D/RS changing only while WR
    is high: WR low 20 ns, setup 40 ns, hold 20 ns, a 60 ns cycle, all in
    spec with the oscillator 1 % fast (2 clocks would be 39.6 ns). It waits
    10, 150 and 150 ms, clears the screen before Display On, sets the
    window once, then loops: rotation unit, RAMWR, 102,400 pixels, 614,571
    clocks a frame. LED1 lights at the first frame, LED2 toggles every 64
    frames, and SW1 starts again.
  - Libero: 2501 LUTs (21 %), 4133 flip-flops, 9 MACCs (Synplify puts the
    multiplications by 319 in MACCs too), 10.3 ns of setup slack at 50 MHz,
    about four minutes; with Clash 1.8, 2475 LUTs and 10.4 ns. The parallel renderer this replaced, with 61 adders
    and 54 comparators, took 5654 LUTs. Yosys, which maps no MACCs, needs
    about 9,700 LUT and carry cells (CFG and ARI1).
- Its check `frame` (`FrameTest.hs`, plain GHC, about a minute) simulates
  the core with short waits and an angle step of 293/1024, and models the
  panel's memory from the bus. It checks:
  - the timing with the oscillator 1 % fast, the command list and the
    pixels each RAMWR takes;
  - that every frame takes as many clocks (it prints the frame rate);
  - that LED1 lights between the clear and the first frame and stays lit,
    that LED2 stays dark over the four frames, and, stepping the sequencer
    through the loop alone, that LED2 toggles every 64 frames;
  - the clear, and four frames (0, 293, 586 and 879/1024 of a turn, one in
    each quarter of a turn), bit for bit against the renderer's functions
    applied to directly evaluated functions, with the rest of the screen
    white;
  - at all 1024 angles, the rotation unit's arithmetic against the exactly
    turned gradients, and that every value fits its type in the window and
    one row past it;
  - against `rsvg-convert --stylesheet` (crispEdges, `!important` against
    the paths' inline styles) of the SVG turned as far
    (`flake-geometry.py --rotate`), in the same place, compared as RGB565
    codes within one step: at most 48 pixels a frame may differ, all on
    edges (11, 21, 16 and 15 with librsvg 2.62).

## Conventions

- Every file has SPDX copyright and license comments (`MIT`,
  "2026 Mika Tammi"). Files that can't hold comments are annotated in
  `REUSE.toml`. The only exception: pictures of the NixOS logo, which are
  CC-BY-4.0 like the logo.
- Every file type has a formatter in `nix/treefmt.nix`, enabled in the
  commit that adds the first file of that type; images excepted, they
  are excluded there. Verilog's is verible.
- Nothing host-specific in the repository: no hostnames, MAC addresses,
  license files or absolute paths of anyone's machine.
- Checks never depend on the login-gated Microchip downloads. CI and
  contributors don't have them.

## Git workflow

- One commit per reasonably sized feature. Docs (README, this file) change
  in the same commit as the feature they describe.
- Subjects in nixpkgs style, `<attr or area>: <summary>`, e.g.
  `libero: init at 2026.1` or `nixos/libero-license: init`. Short bodies:
  why, and facts that aren't obvious from the diff.
- Commit with `git commit -s`. No other trailers.
- `flake.lock` changes only together with the input change that needs them.
- Every commit passes the per-commit gate (see Commands).
- The GitLab repository is the source: merge requests go to its master,
  which CI mirrors to GitHub. Never push to GitHub by hand.
- Corrections to earlier commits go in as `git commit --fixup=<commit>`
  (or `--squash`) and are autosquashed before the merge request. To check
  the squashed series without touching the branch, save the gate as a
  script outside the repository and, in a scratch
  `git worktree add --detach`, run
  `git rebase --autosquash --exec <script> master`.

## Common mistakes to avoid

- `path:` flake inputs, or flake.lock updates riding along in unrelated
  commits.
- Dummy hashes in fixed-output derivations. A commit that pins a download
  is made only once the real hash is known.
- Committing `HANDOFF.md` or other session notes.
- Writing SPDX tag names followed by a colon in prose: `reuse lint`
  parses them anywhere in a file.
