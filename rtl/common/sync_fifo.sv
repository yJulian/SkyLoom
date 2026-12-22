// SPDX-License-Identifier: Apache-2.0
// First-word-fall-through FIFO built from registers. DEPTH: power of two.
module sync_fifo #(
    parameter int unsigned W     = 8,
    parameter int unsigned DEPTH = 4,
    localparam int unsigned AW   = $clog2(DEPTH)
) (
    input  logic         clk_i,
    input  logic         rst_ni,
    input  logic         push_i,
    input  logic [W-1:0] data_i,
    output logic         full_o,
    input  logic         pop_i,
    output logic [W-1:0] data_o,
    output logic         empty_o,
    output logic [AW:0]  count_o
);
  logic [DEPTH-1:0][W-1:0] mem;
  logic [AW:0] wp, rp;
  logic do_push, do_pop;

  assign count_o = wp - rp;
  assign full_o  = count_o == (AW + 1)'(DEPTH);
  assign empty_o = wp == rp;
  assign data_o  = mem[rp[AW-1:0]];
  assign do_push = push_i && !full_o;
  assign do_pop  = pop_i && !empty_o;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      wp <= '0;
      rp <= '0;
    end else begin
      if (do_push) wp <= wp + 1'b1;
      if (do_pop) rp <= rp + 1'b1;
    end

  always_ff @(posedge clk_i) if (do_push) mem[wp[AW-1:0]] <= data_i;

`ifndef SYNTHESIS
  always_ff @(posedge clk_i)
    if (rst_ni) assert (!(push_i && full_o)) else $error("%m: overflow");
`endif
endmodule
