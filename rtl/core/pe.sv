// SPDX-License-Identifier: Apache-2.0
// Processing element for output- and weight-stationary dataflow.
//
// Two pipeline stages: operand -> product register -> partial sum register.
// Every neighbour connection is registered, so the array clock does not
// depend on its size.
//
//   OS: w streams north -> south next to a; psum_q accumulates locally and is
//       shifted south while `drain` is set.
//   WS: w_sh_q is a shadow shift chain that is filled while the array is still
//       computing with w_act_q; `swap` travels with the activation wavefront.
module pe
  import pengine_pkg::*;
(
    input  logic                     clk_i,
    input  logic                     rst_ni,
    // quasi static, only changes while the array is empty
    input  logic                     cfg_ws_i,
    input  logic               [1:0] cfg_prec_i,
    input  logic                     cfg_a_unsigned_i,
    // west -> east
    input  logic        [CONT_W-1:0] a_i,
    input  logic                     a_valid_i,
    input  logic                     a_first_i,
    input  logic                     swap_i,
    input  logic                     w_load_i,
    input  logic                     drain_i,
    output logic        [CONT_W-1:0] a_o,
    output logic                     a_valid_o,
    output logic                     a_first_o,
    output logic                     swap_o,
    output logic                     w_load_o,
    output logic                     drain_o,
    // north -> south
    input  logic        [CONT_W-1:0] w_i,
    input  logic signed [PSUM_W-1:0] psum_i,
    output logic        [CONT_W-1:0] w_o,
    output logic signed [PSUM_W-1:0] psum_o
);
  logic        [CONT_W-1:0] a_q, w_sh_q, w_act_q, w_op;
  logic                     valid_q, first_q, swap_q, load_q, drain_q;
  logic signed       [12:0] prod_d, prod_q;
  logic signed [PSUM_W-1:0] psum_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) {valid_q, first_q, swap_q, load_q, drain_q} <= '0;
    else {valid_q, first_q, swap_q, load_q, drain_q} <=
         {a_valid_i, a_first_i, swap_i, w_load_i, drain_i};
  end

  // Local copy of the configuration: keeps the global nets lightly loaded. The
  // extra cycle is covered because operands follow a change much later.
  logic       ws_q, uns_q;
  logic [1:0] prec_q;
  always_ff @(posedge clk_i) {ws_q, uns_q, prec_q} <= {cfg_ws_i, cfg_a_unsigned_i, cfg_prec_i};

  assign w_op = ws_q ? w_act_q : w_i;

  mac_dot u_mac (
      .prec_i(prec_q), .a_unsigned_i(uns_q),
      .a_i(a_i), .w_i(w_op), .p_o(prod_d)
  );

  always_ff @(posedge clk_i) begin
    if (a_valid_i) begin
      a_q    <= a_i;
      prod_q <= prod_d;
    end
    if (w_load_i || (a_valid_i && !ws_q)) w_sh_q <= w_i;
    if (swap_i) w_act_q <= w_sh_q;
  end

  // one adder shared by both dataflows
  logic signed [PSUM_W-1:0] add_base;
  assign add_base = ws_q ? psum_i : (first_q ? '0 : psum_q);

  always_ff @(posedge clk_i) begin
    if (drain_q) psum_q <= psum_i;
    else if (valid_q) psum_q <= add_base + PSUM_W'(prod_q);
  end

  assign a_o       = a_q;
  assign a_valid_o = valid_q;
  assign a_first_o = first_q;
  assign swap_o    = swap_q;
  assign w_load_o  = load_q;
  assign drain_o   = drain_q;
  assign w_o       = w_sh_q;
  assign psum_o    = psum_q;
endmodule
