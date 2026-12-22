// SPDX-License-Identifier: Apache-2.0
// ROWS x COLS systolic array with input skew, output deskew and drain logic.
//
// All inputs are un-skewed and share one time base. Results leave as complete
// rows (`res_valid_o`):
//   WS: one result row per activation word, in order.
//   OS: ROWS result rows per `drain_start_i`, bottom row (ROWS-1) first.
//
// OS timing contract: with the last operand in cycle T, `drain_start_i` may be
// set in cycle T+ROWS or later. The first operand of the next tile may enter
// in that same cycle: row r shifts for r cycles only, so the drain front moves
// away exactly as fast as the new wavefront arrives.
// WS timing contract: weights are loaded bottom row first in ROWS `w_load_i`
// cycles; `swap_i` precedes the first activation by one cycle; the next load
// may start ROWS-1 cycles after `swap_i`.
module systolic_array
  import pengine_pkg::*;
#(
    parameter int unsigned ROWS   = 32,
    parameter int unsigned COLS   = 32,
    parameter int unsigned TILE_R = 4,
    parameter int unsigned TILE_C = 4
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic       cfg_ws_i,
    input  logic [1:0] cfg_prec_i,
    input  logic       cfg_a_unsigned_i,

    input  logic [ROWS-1:0][CONT_W-1:0] a_i,
    input  logic                        a_valid_i,
    input  logic                        a_first_i,
    input  logic                        swap_i,
    input  logic [COLS-1:0][CONT_W-1:0] w_i,
    input  logic                        w_load_i,
    input  logic                        drain_start_i,

    output logic                        res_valid_o,
    output logic [COLS-1:0][PSUM_W-1:0] res_o
);
  localparam int unsigned NTR = ROWS / TILE_R;
  localparam int unsigned NTC = COLS / TILE_C;

`ifndef SYNTHESIS
  initial begin
    assert (ROWS % TILE_R == 0 && COLS % TILE_C == 0)
    else $fatal(1, "array size must be a multiple of the tile size");
  end
`endif

  // ------------------------------------------------------------ drain window
  localparam int unsigned CW = $clog2(ROWS) + 1;
  logic [CW-1:0] dcnt_q;  // steps already done in this window, ROWS = idle
  logic [CW-1:0] dstep;
  logic          dwin;
  assign dstep = drain_start_i ? '0 : dcnt_q;
  assign dwin  = dstep != CW'(ROWS);
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) dcnt_q <= CW'(ROWS);
    else if (dwin) dcnt_q <= dstep + 1'b1;

  // -------------------------------------------------------------- input skew
  logic [ROWS-1:0][CONT_W-1:0] a_sk;
  logic [ROWS-1:0] v_sk, f_sk, s_sk, l_sk, d_sk;
  logic [COLS-1:0][CONT_W-1:0] w_sk;

  logic load_q;
  delay_line #(.W(1), .RST(1'b1)) u_load (.clk_i, .rst_ni, .d_i(w_load_i), .q_o(load_q));
  for (genvar r = 0; r < ROWS; r++) begin : g_skew_a
    delay_line #(.W(CONT_W), .N(r + 1)) u_a (.clk_i, .rst_ni, .d_i(a_i[r]), .q_o(a_sk[r]));
    delay_line #(.W(1), .RST(1'b1)) u_d (
        .clk_i, .rst_ni, .d_i(dwin && dstep < CW'(r)), .q_o(d_sk[r]));
    assign l_sk[r] = load_q;
  end
  // the control flags are the same for every row: share one delay line
  logic [ROWS-1:0][2:0] ctl_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) ctl_q <= '0;
    else begin
      ctl_q[0] <= {a_valid_i, a_valid_i && a_first_i, swap_i};
      for (int r = 1; r < ROWS; r++) ctl_q[r] <= ctl_q[r-1];
    end
  for (genvar r = 0; r < ROWS; r++) begin : g_ctl
    assign {v_sk[r], f_sk[r], s_sk[r]} = ctl_q[r];
  end
  for (genvar c = 0; c < COLS; c++) begin : g_skew_w
    delay_line #(.W(CONT_W), .N(c + 1)) u_w (.clk_i, .rst_ni, .d_i(w_i[c]), .q_o(w_sk[c]));
  end

  // -------------------------------------------------------------------- tiles
  logic [NTC:0][ROWS-1:0][CONT_W-1:0] a_h;
  logic [NTC:0][ROWS-1:0] v_h, f_h, s_h, l_h, d_h;
  logic [NTR:0][COLS-1:0][CONT_W-1:0] w_v;
  logic [NTR:0][COLS-1:0][PSUM_W-1:0] p_v;

  assign a_h[0] = a_sk;
  assign v_h[0] = v_sk;
  assign f_h[0] = f_sk;
  assign s_h[0] = s_sk;
  assign l_h[0] = l_sk;
  assign d_h[0] = d_sk;
  assign w_v[0] = w_sk;
  assign p_v[0] = '0;

  for (genvar tr = 0; tr < NTR; tr++) begin : g_tr
    for (genvar tc = 0; tc < NTC; tc++) begin : g_tc
`ifdef PENGINE_TILE_MACRO
      pe_tile u_tile (  // hardened 4 x 4 macro
`else
      pe_tile #(.TR(TILE_R), .TC(TILE_C)) u_tile (
`endif
          .clk_i, .rst_ni, .cfg_ws_i, .cfg_prec_i, .cfg_a_unsigned_i,
          .a_i      (a_h[tc][tr*TILE_R+:TILE_R]),
          .a_valid_i(v_h[tc][tr*TILE_R+:TILE_R]),
          .a_first_i(f_h[tc][tr*TILE_R+:TILE_R]),
          .swap_i   (s_h[tc][tr*TILE_R+:TILE_R]),
          .w_load_i (l_h[tc][tr*TILE_R+:TILE_R]),
          .drain_i  (d_h[tc][tr*TILE_R+:TILE_R]),
          .a_o      (a_h[tc+1][tr*TILE_R+:TILE_R]),
          .a_valid_o(v_h[tc+1][tr*TILE_R+:TILE_R]),
          .a_first_o(f_h[tc+1][tr*TILE_R+:TILE_R]),
          .swap_o   (s_h[tc+1][tr*TILE_R+:TILE_R]),
          .w_load_o (l_h[tc+1][tr*TILE_R+:TILE_R]),
          .drain_o  (d_h[tc+1][tr*TILE_R+:TILE_R]),
          .w_i      (w_v[tr][tc*TILE_C+:TILE_C]),
          .psum_i   (p_v[tr][tc*TILE_C+:TILE_C]),
          .w_o      (w_v[tr+1][tc*TILE_C+:TILE_C]),
          .psum_o   (p_v[tr+1][tc*TILE_C+:TILE_C])
      );
    end
  end

  // ------------------------------------------------------------ output deskew
  for (genvar c = 0; c < COLS; c++) begin : g_deskew
    delay_line #(.W(PSUM_W), .N(COLS - c)) u_p (
        .clk_i, .rst_ni, .d_i(p_v[NTR][c]), .q_o(res_o[c]));
  end

  // valid of the bottom PE in column 0
  //   WS: operand at row ROWS-1 -> product register -> psum register
  //   OS: psum is visible one cycle after the drain enable (pipelined enable)
  logic dwin_q, v_ws, v_os;
  delay_line #(.W(1), .N(2), .RST(1'b1)) u_vws (
      .clk_i, .rst_ni, .d_i(v_sk[ROWS-1] && cfg_ws_i), .q_o(v_ws));
  delay_line #(.W(1), .N(1), .RST(1'b1)) u_dw (.clk_i, .rst_ni, .d_i(dwin), .q_o(dwin_q));
  delay_line #(.W(1), .N(1), .RST(1'b1)) u_vos (.clk_i, .rst_ni, .d_i(dwin_q), .q_o(v_os));
  delay_line #(.W(1), .N(COLS), .RST(1'b1)) u_vout (
      .clk_i, .rst_ni, .d_i(v_ws | v_os), .q_o(res_valid_o));

  logic unused;
  assign unused = ^{a_h[NTC], v_h[NTC], f_h[NTC], s_h[NTC], l_h[NTC], d_h[NTC], w_v[NTR]};
endmodule
