// SPDX-License-Identifier: Apache-2.0
// TR x TC block of PEs. This is the unit that is hardened as a macro and then
// replicated; it only has registered nearest-neighbour connections.
module pe_tile
  import pengine_pkg::*;
#(
    parameter int unsigned TR = 4,
    parameter int unsigned TC = 4
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic       cfg_ws_i,
    input  logic [1:0] cfg_prec_i,
    input  logic       cfg_a_unsigned_i,

    input  logic [TR-1:0][CONT_W-1:0] a_i,
    input  logic [TR-1:0]             a_valid_i,
    input  logic [TR-1:0]             a_first_i,
    input  logic [TR-1:0]             swap_i,
    input  logic [TR-1:0]             w_load_i,
    input  logic [TR-1:0]             drain_i,
    output logic [TR-1:0][CONT_W-1:0] a_o,
    output logic [TR-1:0]             a_valid_o,
    output logic [TR-1:0]             a_first_o,
    output logic [TR-1:0]             swap_o,
    output logic [TR-1:0]             w_load_o,
    output logic [TR-1:0]             drain_o,

    input  logic [TC-1:0][CONT_W-1:0] w_i,
    input  logic [TC-1:0][PSUM_W-1:0] psum_i,
    output logic [TC-1:0][CONT_W-1:0] w_o,
    output logic [TC-1:0][PSUM_W-1:0] psum_o
);
  logic [TR-1:0][TC:0][CONT_W-1:0] a;
  logic [TR-1:0][TC:0]             v, f, s, l, d;
  logic [TR:0][TC-1:0][CONT_W-1:0] w;
  logic [TR:0][TC-1:0][PSUM_W-1:0] p;

  assign w[0]   = w_i;
  assign p[0]   = psum_i;
  assign w_o    = w[TR];
  assign psum_o = p[TR];

  for (genvar r = 0; r < TR; r++) begin : g_row
    assign a[r][0] = a_i[r];
    assign v[r][0] = a_valid_i[r];
    assign f[r][0] = a_first_i[r];
    assign s[r][0] = swap_i[r];
    assign l[r][0] = w_load_i[r];
    assign d[r][0] = drain_i[r];
    assign a_o[r]       = a[r][TC];
    assign a_valid_o[r] = v[r][TC];
    assign a_first_o[r] = f[r][TC];
    assign swap_o[r]    = s[r][TC];
    assign w_load_o[r]  = l[r][TC];
    assign drain_o[r]   = d[r][TC];

    for (genvar c = 0; c < TC; c++) begin : g_col
      pe u_pe (
          .clk_i, .rst_ni, .cfg_ws_i, .cfg_prec_i, .cfg_a_unsigned_i,
          .a_i(a[r][c]), .a_valid_i(v[r][c]), .a_first_i(f[r][c]),
          .swap_i(s[r][c]), .w_load_i(l[r][c]), .drain_i(d[r][c]),
          .a_o(a[r][c+1]), .a_valid_o(v[r][c+1]), .a_first_o(f[r][c+1]),
          .swap_o(s[r][c+1]), .w_load_o(l[r][c+1]), .drain_o(d[r][c+1]),
          .w_i(w[r][c]), .psum_i(p[r][c]), .w_o(w[r+1][c]), .psum_o(p[r+1][c])
      );
    end
  end
endmodule
