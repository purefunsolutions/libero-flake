// SPDX-FileCopyrightText: 2026 Mika Tammi
// SPDX-License-Identifier: MIT
//
// Top level of hello-fpga-mss: the SmartFusion 2's on-chip 50 MHz RC
// oscillator feeds FCCC_C0, whose GL0 clocks both the microcontroller
// subsystem (MSS, sf2_mss: its CLK_BASE, and FIC_0 at the same rate) and
// hello_mss_core, the Clash design, which reads the eNVM through FIC_0's
// AHB-Lite slave interface. The Cortex-M3 stays in reset: the fabric is the
// MSS's only bus master. Libero generates FCCC_C0 and sf2_mss from their
// configuration in package.nix.

// The oscillator primitive from the SmartFusion 2 macro library, declared
// as a black box for synthesis only: simulators use the library's model of
// it, which this empty module would hide. Synplify knows SYSRESET itself.
`ifdef SYNTHESIS
(* blackbox *)
module RCOSC_25_50MHZ (
    CLKOUT
)  /* synthesis syn_black_box */;
  output CLKOUT;
endmodule
`endif

module hello_mss (
    input  DEVRST_N,
    output LED1,
    output LED2,
    output LED3
);
  wire osc, clk, lock, por_n, mss_ready;
  wire [31:0] haddr, hrdata;
  wire [1:0] htrans;
  wire hready, hresp;

  RCOSC_25_50MHZ rcosc (.CLKOUT(osc));
  FCCC_C0 ccc (
      .RCOSC_25_50MHZ(osc),
      .GL0(clk),
      .LOCK(lock)
  );

  // Low from power-up, or from DEVRST_N, until the device is ready: the
  // fabric's flip-flops have no power-up value of their own.
  SYSRESET sysreset (
      .DEVRST_N(DEVRST_N),
      .POWER_ON_RESET_N(por_n)
  );

  // The core's reset: from power-up until the PLL locked and the MSS left
  // reset, released on the clock.
  reg [1:0] ready;
  always @(posedge clk or negedge por_n)
    if (!por_n) ready <= 2'b00;
    else ready <= {ready[0], lock & mss_ready};

  // FIC_0's slave interface: AHB-Lite, without HBURST and HPROT. The core
  // reads words, and is the interface's only master: HSEL always, and
  // HREADY is the slave's own HREADYOUT.
  sf2_mss mss (
      .MCCC_CLK_BASE(clk),
      .MCCC_CLK_BASE_PLL_LOCK(lock),
      .M3_RESET_N(1'b0),
      .MSS_RESET_N_F2M(por_n),
      .MSS_RESET_N_M2F(mss_ready),
      .FIC_0_AHB_S_HADDR(haddr),
      .FIC_0_AHB_S_HTRANS(htrans),
      .FIC_0_AHB_S_HSIZE(2'b10),
      .FIC_0_AHB_S_HWRITE(1'b0),
      .FIC_0_AHB_S_HWDATA(32'd0),
      .FIC_0_AHB_S_HSEL(1'b1),
      .FIC_0_AHB_S_HREADY(hready),
      .FIC_0_AHB_S_HMASTLOCK(1'b0),
      .FIC_0_AHB_S_HRDATA(hrdata),
      .FIC_0_AHB_S_HREADYOUT(hready),
      .FIC_0_AHB_S_HRESP(hresp)
  );

  hello_mss_core core (
      .CLK(clk),
      .RESET_N(ready[1]),
      .HRDATA(hrdata),
      .HREADY(hready),
      .HRESP(hresp),
      .HADDR(haddr),
      .HTRANS(htrans),
      .LED1(LED1),
      .LED2(LED2),
      .LED3(LED3)
  );
endmodule
