// SPDX-License-Identifier: Apache-2.0
// Splits a linear transfer into AXI bursts that respect the 4 KiB boundary.
module burst_split #(
    parameter int unsigned BEAT_BYTES = 64,
    parameter int unsigned MAX_BURST  = 64  // beats, <= 256
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        start_i,
    input  logic [63:0] addr_i,
    input  logic [15:0] len_i,   // beats, > 0
    output logic        busy_o,

    output logic        valid_o,
    input  logic        ready_i,
    output logic [63:0] addr_o,
    output logic [7:0]  axlen_o,
    output logic        last_o
);
  localparam int unsigned BB   = $clog2(BEAT_BYTES);
  localparam int unsigned PAGE = 4096 / BEAT_BYTES;
  localparam int unsigned CAP  = MAX_BURST < PAGE ? MAX_BURST : PAGE;

  logic [63:0] addr_q;
  logic [15:0] rem_q, to_page, n;
  assign to_page = 16'(PAGE) - 16'(addr_q[11:BB]);
  always_comb begin
    n = rem_q;
    if (n > 16'(CAP)) n = 16'(CAP);
    if (n > to_page) n = to_page;
  end
  assign busy_o  = rem_q != '0;
  assign valid_o = busy_o;
  assign addr_o  = addr_q;
  assign axlen_o = 8'(n - 16'd1);
  assign last_o  = n == rem_q;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) rem_q <= '0;
    else if (start_i) rem_q <= len_i;
    else if (valid_o && ready_i) rem_q <= rem_q - n;
  always_ff @(posedge clk_i)
    if (start_i) addr_q <= {addr_i[63:BB], BB'(0)};
    else if (valid_o && ready_i) addr_q <= addr_q + (64'(n) << BB);
endmodule
