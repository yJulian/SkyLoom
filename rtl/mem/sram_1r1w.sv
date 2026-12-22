// SPDX-License-Identifier: Apache-2.0
// 1 read / 1 write synchronous SRAM with byte enables, read latency 2
// (macro access + output register).
//
// Synthesis:
//   PENGINE_SKY130_SRAM  map to the OpenRAM macros of the SKY130 PDK: 256 x 32
//                        up to 256 words, 512 x 32 above. Read data appears after
//                        the falling clock edge.
//   PENGINE_SRAM_BBOX    leave an empty module (logic-only area reports)
//   neither              register based memory
module sram_1r1w #(
    parameter int unsigned WIDTH = 32,   // multiple of 8 (32 for macros)
    parameter int unsigned DEPTH = 512,
    localparam int unsigned AW   = DEPTH > 1 ? $clog2(DEPTH) : 1
) (
    input  logic               clk_i,
    input  logic               we_i,
    input  logic [AW-1:0]      waddr_i,
    input  logic [WIDTH-1:0]   wdata_i,
    input  logic [WIDTH/8-1:0] wbe_i,
    input  logic               re_i,
    input  logic [AW-1:0]      raddr_i,
    output logic [WIDTH-1:0]   rdata_o
`ifdef PENGINE_SRAM_BBOX
);
endmodule
`else
);
  logic re_q;
  always_ff @(posedge clk_i) re_q <= re_i;

`ifdef PENGINE_SKY130_SRAM
  localparam int unsigned NW = WIDTH / 32;
  localparam int unsigned MD = DEPTH > 256 ? 512 : 256;  // words per macro
  localparam int unsigned MA = $clog2(MD);
  localparam int unsigned ND = (DEPTH + MD - 1) / MD;
  localparam int unsigned BW = ND > 1 ? $clog2(ND) : 1;
  logic [ND-1:0][WIDTH-1:0] dout;
  logic [BW-1:0] wsel, rsel, rsel_q;
  logic [MA-1:0] wa, ra;
  assign wa   = MA'(waddr_i);
  assign ra   = MA'(raddr_i);
  assign wsel = ND > 1 ? BW'(32'(waddr_i) >> MA) : '0;
  assign rsel = ND > 1 ? BW'(32'(raddr_i) >> MA) : '0;
  for (genvar d = 0; d < ND; d++) begin : g_d
    logic csb_w, csb_r;
    assign csb_w = !(we_i && wsel == BW'(d));
    assign csb_r = !(re_i && rsel == BW'(d));
    for (genvar w = 0; w < NW; w++) begin : g_w
      if (MD == 512) begin : g_2k
        sky130_sram_2kbyte_1rw1r_32x512_8
`ifndef SYNTHESIS
            #(.VERBOSE(0))
`endif
            u_macro (
            .clk0(clk_i), .csb0(csb_w), .web0(1'b0), .wmask0(wbe_i[4*w+:4]), .addr0(wa),
            .din0(wdata_i[32*w+:32]), .dout0(),
            .clk1(clk_i), .csb1(csb_r), .addr1(ra), .dout1(dout[d][32*w+:32]));
      end else begin : g_1k
        sky130_sram_1kbyte_1rw1r_32x256_8
`ifndef SYNTHESIS
            #(.VERBOSE(0))
`endif
            u_macro (
            .clk0(clk_i), .csb0(csb_w), .web0(1'b0), .wmask0(wbe_i[4*w+:4]), .addr0(wa),
            .din0(wdata_i[32*w+:32]), .dout0(),
            .clk1(clk_i), .csb1(csb_r), .addr1(ra), .dout1(dout[d][32*w+:32]));
      end
    end
  end
  always_ff @(posedge clk_i) begin
    if (re_i) rsel_q <= rsel;
    if (re_q) rdata_o <= dout[rsel_q];
  end
`else
  logic [WIDTH-1:0] mem [DEPTH];
  logic [WIDTH-1:0] rd_q;
  always_ff @(posedge clk_i) begin
    if (we_i)
      for (int b = 0; b < WIDTH / 8; b++) if (wbe_i[b]) mem[waddr_i][8*b+:8] <= wdata_i[8*b+:8];
    if (re_i) begin
      rd_q <= mem[raddr_i];
`ifndef SYNTHESIS
      // Real dual-port macros do not define read-during-write to the same
      // address. Return garbage so that tests catch missing synchronisation.
      if (we_i && waddr_i == raddr_i) rd_q <= ~mem[raddr_i];
`endif
    end
    if (re_q) rdata_o <= rd_q;
  end
`endif
endmodule
`endif
