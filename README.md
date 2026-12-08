<!--
SPDX-FileCopyrightText: 2026 Mika Tammi
SPDX-License-Identifier: MIT
-->

# libero-flake

Nix flake for the Microchip Libero SoC FPGA toolchain. Libero covers
PolarFire, PolarFire SoC, SmartFusion 2, IGLOO 2, RTG4, RT PolarFire and
RT PolarFire SoC. The first board here is Microchip's Hello FPGA kit,
below with a webcam watching its LEDs.

<img src="docs/setup.jpg" width="379" alt="The Hello FPGA kit next to its box, its LEDs lit, and a webcam pointed at it">

## Platforms

Microchip ships Libero SoC, FlashPro Express and the FlexLM license
daemons for x86_64 only:

| Platform       | Vendor support                                 | In this flake                    |
| -------------- | ---------------------------------------------- | -------------------------------- |
| x86_64-linux   | RHEL/AlmaLinux 8 and 9, Ubuntu 22.04 and 24.04 | vendor tools and everything else |
| Windows 11     | full, including node-locked licenses           | not packaged                     |
| aarch64-linux  | none                                           | portable parts only              |
| aarch64-darwin | none                                           | portable parts only              |

On aarch64-linux the x86_64-linux packages still work through binary
translation, for example in a VM with Rosetta and
`extra-platforms = x86_64-linux`. On macOS, run them on such a VM or on an
x86_64-linux host.

## Libero SoC

1. Download "Libero SoC Design Suite Version 2026.1 Full Installer" for
   Linux (`libero_soc_2026.1_offline_lin.zip`, about 19 GB) from
   Microchip's FPGA software downloads page; this needs a free Microchip
   account. Check it against the sha256sum published there.
1. Add it to the Nix store with `nix-store --add-fixed sha256 <file>`, and
   keep a copy outside the store.
1. Build it on the x86_64-linux machine that will run it:
   `nix build .#libero`. The installation takes about 24 GB; the Identify
   debugger is left out unless the package is overridden with
   `withIdentify`.

The HDL simulators come from the same download, as packages of their own:
`libero-questasim`, QuestaSim ME, Libero's default simulator (7.2 GB),
and `libero-modelsim`, ModelSim ME Pro (0.75 GB). The license covers
both. The runners use them to simulate designs (see Simulating below);
Libero's own GUI finds them with
`libero.override { simulators = [libero-questasim libero-modelsim]; }`.

IP cores, such as the clock conditioning circuits with their PLLs, come from
the same download: `nix build .#libero-megavault` unpacks its MegaVault,
every core as of the release (5.8 GB). Only designs with IP cores need it,
and builds never download cores from Microchip's catalog. The cores'
documentation (about 250 MB) is its `doc` output,
`nix build .#libero-megavault.doc`.

On NixOS, `nixosModules.libero` installs it for all users and points it
at a license server (see below):

```nix
{lib, ...}: {
  imports = [libero-flake.nixosModules.libero];
  nixpkgs.config = {
    allowUnfreePredicate = pkg:
      builtins.elem (lib.getName pkg) [
        "libero"
        "libero-unwrapped"
        "libero_soc_2026.1_offline_lin.zip"
      ];
    # nixpkgs marks gtk2 for removal; the FHS environment needs it.
    problems.handlers."gtk+".broken = "ignore";
  };
  programs.libero = {
    enable = true;
    licenseServer = "1702@licenses.example.org";
  };
}
```

`libero-flake.lib.unfreeNames` lists all of this flake's unfree packages
and the downloads they are built from, so a predicate built on it needs no
change when their versions do:

```nix
{lib, ...}: {
  nixpkgs.config.allowUnfreePredicate = pkg:
    builtins.elem (lib.getName pkg) libero-flake.lib.unfreeNames;
}
```

Flakes that use this one can fetch the installer from elsewhere, for
example from a private mirror (see the license daemons below). It is the
`installer` argument of `libero.unwrapped` and of every other package
built from it, so an overlay after `overlays.default` can replace it:

```nix
_final: prev: let
  inherit (prev.libero.unwrapped) src;
  installer = import <nix/fetchurl.nix> {
    url = "https://mirror.example.org/${src.name}";
    inherit (src) name;
    hash = src.outputHash;
  };
in {
  libero = prev.libero.override {
    unwrapped = prev.libero.unwrapped.override {inherit installer;};
  };
  libero-megavault = prev.libero-megavault.override {inherit installer;};
  libero-questasim = prev.libero-questasim.override {inherit installer;};
  libero-modelsim = prev.libero-modelsim.override {inherit installer;};
}
```

## License server

Libero needs a FlexLM license server, even on a single machine: on Linux,
Microchip only offers floating licenses. The free Silver license covers
SmartFusion 2 and IGLOO 2 up to 25K logic elements and the smaller
PolarFire parts. It has one seat, is valid for a year, and is tied to the
MAC address of the license server, which Microchip expects to be a
physical x86_64 machine (VMs are not supported).

1. Download the Linux license daemons,
   `Linux_Licensing_Daemon_11.19.6.0_64-bit.tar.gz`, with a free Microchip
   account (Daemons tab of Microchip's FPGA licensing page), and add the
   tarball to the Nix store: `nix-store --add-fixed sha256 <file>`.
1. On the license server, run `nix run .#lmhostid` and pick the MAC
   address of a physical network interface.
1. At <https://www.microchipdirect.com/fpga-software-products>, choose
   "Request Free License" and register a Silver floating license for that
   MAC address. The license file arrives by email.
1. Enable the NixOS module, with the license file kept outside the Nix
   store:

```nix
{config, lib, ...}: {
  imports = [libero-flake.nixosModules.libero-license];
  nixpkgs.config.allowUnfreePredicate = pkg:
    builtins.elem (lib.getName pkg) [
      "libero-license-daemons"
      "Linux_Licensing_Daemon_11.19.6.0_64-bit.tar.gz"
    ];
  services.libero-license = {
    enable = true;
    licenseFile = "/etc/nixos/libero-license.dat";
  };
  # Open lmgrd and the vendor daemons on one interface only.
  networking.firewall.interfaces.wg0.allowedTCPPorts =
    config.services.libero-license.ports;
}
```

The service reads the license as a systemd credential, rewrites its SERVER
line and daemon paths at every start, and pins the vendor daemons to fixed
ports (1703 to 1705 by default), so the emailed file is used as it is.
Clients point `LM_LICENSE_FILE`, `SNPSLMD_LICENSE_FILE` and, for the
simulators, `SALT_LICENSE_SERVER` at `1702@<server>`. lmgrd tells them the
host name from the SERVER line, which must resolve for them too; if it
doesn't, set `services.libero-license.hostName` to an IP address they
reach the server at.

Flakes that use this one can fetch the tarball from elsewhere instead,
for example from a private mirror, by overriding the package's `src`.
Nix's built-in fetcher reads `nix.settings.netrc-file`, so the mirror
can sit behind basic auth; with the same name and hash, the store path
stays the same. Microchip's files must not be made public.

```nix
libero-license-daemons.overrideAttrs (old: {
  src = import <nix/fetchurl.nix> {
    url = "https://mirror.example.org/${old.src.name}";
    inherit (old.src) name;
    hash = old.src.outputHash;
  };
})
```

On NixOS, set it as `services.libero-license.package`.

## Designs

`mkLiberoProject` (in `overlays.default`) turns HDL and constraints into a
Libero project bundle. The bundle holds the sources plus Tcl that creates
the project, runs synthesis, place and route and timing analysis, and
exports the programming files. Building a bundle needs no Microchip
software.

A design can also configure IP cores from Libero's catalog, such as a
clock conditioning circuit that multiplies a clock with its PLL. They come
from `libero-megavault`: the runner gives Libero a writable copy of its
vault, and Libero derives the cores' clock constraints, so the design's
timing constraints need not repeat them.

A SmartFusion 2 design can use the MSS too, the hard microcontroller
subsystem with the Cortex-M3, the eNVM and the eSRAM, as a component its
HDL instantiates. `mss` names the subsystem's instances to turn off and on
and their parameters, as Libero's Tcl export of an MSS component has them,
and `mss.envmClients` the files that programming writes into the eNVM:

```nix
mss = {
  name = "sf2_mss"; # the module the HDL instantiates
  disabled = ["MMUART_0" "MMUART_1"];
  instances.RESET.FAB_M3_RESET_N_USED = true; # a port to hold the M3 in reset
  envmClients = [
    {
      name = "boot";
      file = ./boot.hex; # Intel HEX
      baseAddress = 256; # bytes into the eNVM, a multiple of 128
      words = 1024; # of 32 bits
    }
  ];
};
```

With eNVM clients, the programming files program the eNVM as well as the
fabric. Libero's usual way to the MSS, the System Builder, is left out: it
can't hold the Cortex-M3 in reset while the fabric uses the MSS.

Libero's tools run with their defaults but for what `toolParams` sets,
their `configure_tool` parameters as Libero's help names them ("Tcl
Commands"):

```nix
toolParams.PLACEROUTE.EFFORT_LEVEL = true; # high-effort layout
```

Each bundle comes with these tests:

- a dry run of its Tcl with every Libero command stubbed out, building
  and, with a testbench, simulating;
- its runner against a stub Libero;
- for SmartFusion 2 and IGLOO 2, synthesis with Yosys' `synth_sf2`, which
  reports LUT, flip-flop and carry usage without a license. Designs with
  IP cores or an MSS skip it: Libero generates their HDL.

### Building with Libero

Libero checks its license out from a FlexLM server over the network, which
a Nix build cannot reach. So Nix only builds the bundle and a runner
script; `nix run` executes the runner on an x86_64-linux machine:

```sh
LM_LICENSE_FILE=1702@licenses.example.org nix run .#<design> -- -o out/<design>
```

The runner copies the bundle to a scratch directory and runs Libero
headless with its own `HOME`. It moves the programming files, reports and
logs to the output directory (default `./out/<design>`) only when every
requested programming file was exported. The free license has a single
seat: runs on one host take turns, and while the seat is in use elsewhere
the runner retries with backoff.

A design with eNVM clients gets new eNVM content without synthesis or
place and route: keep a build's work directory with `--keep-work`, change
nothing but the eNVM files' contents, and give the directory to the
runner. It refuses a design that changed in anything else.

```sh
nix run .#<design> -- --keep-work    # prints the work directory
nix run .#<design> -- --update-envm /tmp/<design>.XXXXXX -o out/<design>-update
```

`libero-report-summary` reads a build's reports and prints what it used of
the device and its worst setup slack, a Markdown table row (`--json` for
everything):

```sh
$ nix run .#libero-report-summary -- out/hello-fpga-mss
| hello-fpga-mss | 136 | 74 | 0 | 0 | 0 | 50 MHz | 14.931 ns | 197.3 MHz |
```

The columns: design, 4LUT, DFF, RAM1K18, RAM64x18, MACC, clock, worst
setup slack and the clock's fmax at that slack.

### Simulating

A design's testbenches (`testbenches` in `mkLiberoProject`) are simulated
by the same runner: before synthesis, after it, or after place and route
with the routed timing. `--testbench` picks one by its name; the first is
the default.

```sh
nix run .#<design> -- --simulate                  # before synthesis, QuestaSim
nix run .#<design> -- --simulate=postsynth        # the synthesized netlist
nix run .#<design> -- --simulate=postlayout       # the routed netlist and its timing
nix run .#<design> -- --simulate --testbench <name>
nix run .#<design> -- --simulate --simulator modelsim
nix run .#<design> -- --simulate --vcd            # a VCD of the testbench's signals
nix run .#<design> -- --simulate --gui            # the simulator's GUI
```

Libero compiles the design with Microchip's simulation libraries, after
synthesizing, placing and routing it as far as the stage needs, and runs
the simulator. The runner writes the simulator's log and Libero's logs to
`./out/<design>-<testbench>-<stage>-<simulator>`, and exits with status 5
if the testbench failed: `$error` or `$fatal`, a VHDL assertion of
severity error or failure, or a mismatch of Clash's `outputVerifier`.
Testbenches are written by hand in (System)Verilog or VHDL, or generated
by Clash.

A VCD, with `--vcd` of the testbench's own signals or with `--vcd-all` of
every signal of the design, grows with the simulated time: a testbench
with a clock of its own, as Clash's have, makes gigabytes per simulated
second, and ModelSim, a 32-bit program, can't write more than 2 GiB.
GTKWave or Surfer show VCDs on any system.

With `--gui`, the testbench runs in the simulator's GUI, with its signals
in the wave window. It stops at the testbench's end and the GUI stays
open; quitting it ends the run, which is then judged by the GUI's log.
That needs an X display: over SSH, `ssh -X` (XQuartz on macOS). The
simulators find the license server through `SALT_LICENSE_SERVER`, which
defaults to `LM_LICENSE_FILE`.

`hello-fpga-blinky`'s testbench `chip` in QuestaSim's GUI, and below in
ModelSim's (`--simulator modelsim`), zoomed in on its end: LED1 lights
(goes low) at 671,089,640 ns, and goes dark when the testbench presses
SW1 100 ns later.

![QuestaSim's wave window with SW1 and LED1 to LED3](docs/questasim-gui-wave-zoom.png)

![ModelSim's wave window with SW1 and LED1 to LED3](docs/modelsim-gui-wave-zoom.png)

## Hello FPGA kit

Microchip's M2S-HELLO-FPGA-KIT carries a SmartFusion 2 M2S010-1VFG256 (hard
Cortex-M3, 12,084 LUT4 logic elements), a 50 MHz oscillator, three LEDs
and two push buttons on the FPGA, and a PIC32 that programs the FPGA over
USB. `hello-fpga-blinky` is a Clash counter on the three LEDs; SW1 resets
it. It runs from the SmartFusion 2's on-chip 50 MHz oscillator, like
Microchip's demo designs for the kit, instead of the board's oscillator.

`hello-fpga-blinky-pll` is the same counter at 400 MHz, the most a clock
conditioning circuit (CCC) puts out: the CCC's PLL multiplies the on-chip
oscillator, and Libero derives the clock constraints. It is the example of
a design with IP cores.

`hello-fpga-blinky` has two testbenches. `chip`, `blinky_tb.v`, releases
SW1 and checks that LED1 lights 2^25 oscillator periods later, 0.67 s:
the carry out of the counter's 25 lower bits. It runs at every stage:
QuestaSim takes about a minute before synthesis, 8 minutes after it and
half an hour with the routed timing; ModelSim, which Libero runs without
QuestaSim's `+acc`, takes 45 s, 6 and 14 minutes. `core` is written in
Clash (`testBench` in `Blinky.hs`): a counter of its own predicts the
Clash module's LEDs, compared every cycle until LED1 lights at cycle
2^25, in under a minute. It runs before synthesis only: the synthesized
module has other ports. `hello-fpga-blinky-pll`'s testbench is the same
at 400 MHz, until cycle 2^28: five and a half minutes with QuestaSim,
three with ModelSim.

`hello-fpga-mss` uses the SmartFusion 2's MSS, the example of `mss`. A
Clash AHB-Lite master in the fabric reads 256 words that the programming
file writes into the eNVM, through the MSS's FIC_0, over and over, while
the Cortex-M3 is held in reset. The last word is a hash of the others:
LED1 lights once a pass checks out, LED3 if one doesn't, and LED2 blinks.
Its testbench `chip` sees LED1 light after 46.7 us, before synthesis and
after it.

```sh
nix build .#hello-fpga-blinky    # Clash -> Verilog -> Libero bundle
nix build .#checks.<system>.hello-fpga-blinky-yosys    # LUT and FF usage
nix run .#hello-fpga-blinky -- --simulate    # testbench chip, with Libero
nix run .#hello-fpga-blinky -- --simulate --testbench core
```

The kit's LCD board carries a 3.5" panel of 480 by 320 pixels with an
ILI9488 controller, on an 8-bit parallel bus. `hello-fpga-nixos-logo`
turns the NixOS logo on it at 81 frames a second: the rainbow snowflake
from [NixOS/nixos-artwork][nixos-artwork], which the build downloads.
Below, the kit drawing it, photographed and through the webcam; neither
camera gets the panel's colours quite right.

<img src="docs/nixos-logo.jpg" height="290" alt="The Hello FPGA kit's LCD showing the NixOS rainbow snowflake">
<img src="docs/nixos-logo-webcam.jpg" height="290" alt="The same LCD through the webcam">

No memory holds the picture. Each edge of the snowflake's six lambdas is
a linear function of the pixel's position, stepped by one addition per
pixel. So are the lambdas' gradients, and the logo's own column. A pixel
is inside a lambda when an odd number of its edges cross that column
above it, the SVG's own rule, and takes its colour from the lambda's
gradient. `flake-geometry.py` derives these functions from the SVG.

Turning the logo turns the gradients of these functions. Before each
frame, a rotation unit works them out for the new angle with four math
blocks; they first give it the angle's sine and cosine, by turning a
coarse angle's from a small table by the rest. The logo turns clockwise by
1/1024 of a turn a frame, a whole turn in 12.6 s.

A pixel takes six clocks on the bus, and the renderer handles one lambda
a clock. Each function's values for the six lambdas sit in a ring that
turns past a single adder, so eleven adders step all 61 functions. The
design takes 2,501 of the SmartFusion 2's 12,084 LUTs.

The frame rate comes from the panel's bus:

- The ILI9488 takes a byte in no less than 40 ns. Three clocks of the
  50 MHz oscillator, 60 ns, are enough even when the oscillator runs 1 %
  fast.
- A pixel takes two bytes, in 16-bit colour.
- Only the 320 by 320 square that the logo turns in is written again.

A frame takes 614,571 clocks, which gives 81.36 frames a second. LED2
toggles every 64 frames; timed with the webcam, the kit makes 81.34. The
panel refreshes itself at 61 Hz. Its tearing-effect signal, which would
let frames wait for the refresh, isn't connected on the LCD board, so a
frame can tear. Between two frames the logo's tips move about a pixel,
though, so it doesn't show. LED1 lights when the frames start, and SW1
starts again.

Its check `frame` needs no Microchip software:

- It simulates the Clash design clock by clock and models the panel's
  memory from what the design writes to it.
- It checks the panel's timing and commands, and that every frame takes
  the same number of clocks.
- It compares the first four frames, turned by 0°, 103°, 206° and 309°,
  bit for bit with a direct model of the renderer.
- It compares them with `rsvg-convert`'s renderings of the SVG turned as
  far: 11 to 21 pixels on edges differ.

```sh
nix build .#checks.<system>.hello-fpga-nixos-logo-frame    # frame-N.png, diff-N.png
nix run .#hello-fpga-nixos-logo    # Libero: out/hello-fpga-nixos-logo/
nix run .#flash-hello-fpga -- out/hello-fpga-nixos-logo
```

The NixOS logo was designed by Simon Frankau and revised by Tim
Cuthbertson. It is licensed under CC BY 4.0; piegames added the rainbow
variant to nixos-artwork.

## Programming the Hello FPGA kit

The kit's on-board PIC32 programs the SmartFusion 2 from a DirectC `.dat`
file sent over the kit's USB serial port; no FlashPro is needed.
`flash-hello-fpga` finds the kit by its USB ID and programs it, on Linux
and on macOS:

```sh
nix run .#hello-fpga-blinky    # Libero, see above: out/hello-fpga-blinky/
nix run .#flash-hello-fpga     # programs the only .dat in out/*/
```

Give it a `.dat` file or a directory with one, and `--port` when more than
one MCP2221A is attached. It runs `hello-fpga program` from
`hello-fpga-cli`, which can also verify and erase the FPGA, read its core
power and bridge its UART (`nix run .#hello-fpga-cli -- --help`).
`hello-fpga-cli` is packaged from [captndo/hello-fpga-cli][hello-fpga-cli],
which has no license yet.

### Serial port access on Linux

The kit's serial port, `/dev/ttyACM*`, belongs to the `dialout` group. The
udev rules in `hello-fpga-udev-rules` give the user logged in at the
machine access to it, add the name `/dev/hello-fpga`, and keep
ModemManager from probing it. The kit's USB bridge, an MCP2221A, keeps
Microchip's generic USB ID, so the rules apply to any MCP2221A. On NixOS:

```nix
{
  imports = [libero-flake.nixosModules.hello-fpga];
  hardware.hello-fpga.enable = true;
}
```

Elsewhere, install them with

```sh
sudo cp "$(nix build --no-link --print-out-paths .#hello-fpga-udev-rules)"/lib/udev/rules.d/70-hello-fpga.rules /etc/udev/rules.d/
```

and replug the kit. Over SSH, access needs the `dialout` group.

## Development

```sh
nix fmt                          # format everything
nix flake check --all-systems    # evaluate all systems, check this one
nix run .#optimize-screenshots -- docs/<new>.png    # before committing one
```

`nix flake check` never needs the Microchip downloads. Every commit passes
the checks of all three systems; `CLAUDE.md` has the command.

## License

The Nix code and scripts in this repository are licensed under the MIT
license, see `LICENSES/MIT.txt`. Microchip's software is proprietary: every
user downloads it from Microchip themselves, and nothing built from it may
be redistributed. The pictures of the kit's LCD, `docs/nixos-logo*.jpg`,
show the NixOS logo and are licensed under CC BY 4.0 like the logo, see
`LICENSES/CC-BY-4.0.txt`.

[hello-fpga-cli]: https://github.com/captndo/hello-fpga-cli
[nixos-artwork]: https://github.com/NixOS/nixos-artwork/tree/master/logo
