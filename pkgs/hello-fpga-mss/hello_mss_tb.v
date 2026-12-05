// SPDX-FileCopyrightText: 2026 Mika Tammi
// SPDX-License-Identifier: MIT
//
// Testbench of hello-fpga-mss, for every simulation stage (the runner's
// --simulate): the whole chip, with the MSS's simulation model reading the
// eNVM client from the memory file Libero writes for it. LED1 must light
// once the first pass over the client checked out, and stay lit through
// the next passes, while LED3 never lights. The MSS leaves reset 10.7 us
// in, and a pass takes 35.8 us.
`timescale 1ns / 1ps

module hello_mss_tb;
  wire LED1, LED2, LED3;

  hello_mss dut (
      .DEVRST_N(1'b1),
      .LED1(LED1),
      .LED2(LED2),
      .LED3(LED3)
  );

  initial begin
    @(negedge LED1);
    $display("LED1 lit at %0.1f ns", $realtime);
    #200000;
    if (LED1 !== 1'b0) $error("LED1 went dark: a later pass did not check out");
    if (LED3 !== 1'b1) $error("LED3 lit");
    $finish;
  end

  always @(negedge LED3) $error("LED3 lit at %0.1f ns: a pass did not check out", $realtime);

  // The oscillator never stops, so the simulation only ends by $finish.
  initial begin
    #1000000;
    $fatal(1, "LED1 did not light");
  end
endmodule
