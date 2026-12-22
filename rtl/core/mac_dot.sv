// SPDX-License-Identifier: Apache-2.0
// Multi-precision dot product of two 8 bit containers (purely combinational).
//
//   A8W4 : two 5x4 multipliers fused into one 8x4 product
//   A4W4 : the same two multipliers used independently
//   A2W2 : four dedicated 3x2 multipliers
//   A1W1 : XNOR + popcount
//
// Activations are signed or unsigned, weights are always signed. Operands of
// inactive sub-units are forced to zero so that they do not toggle.
module mac_dot
  import pengine_pkg::*;
(
    input  logic        [1:0] prec_i,
    input  logic              a_unsigned_i,
    input  logic        [7:0] a_i,
    input  logic        [7:0] w_i,
    output logic signed [12:0] p_o
);
  logic is8, is4, is2, is1, sgn;
  assign is8 = prec_i == PREC_A8W4;
  assign is4 = prec_i == PREC_A4W4;
  assign is2 = prec_i == PREC_A2W2;
  assign is1 = prec_i == PREC_A1W1;
  assign sgn = ~a_unsigned_i;

  // ---- 8b / 4b path
  logic signed [4:0] ah, al;
  logic signed [3:0] wh, wl;
  logic signed [8:0] ph, pl;
  logic              nib;
  assign nib = is8 | is4;
  assign ah  = nib ? {sgn & a_i[7], a_i[7:4]} : '0;
  assign al  = nib ? {is4 & sgn & a_i[3], a_i[3:0]} : '0;
  assign wl  = nib ? w_i[3:0] : '0;
  assign wh  = is8 ? w_i[3:0] : is4 ? w_i[7:4] : '0;
  assign ph  = ah * wh;
  assign pl  = al * wl;

  logic signed [12:0] nib_sum;
  assign nib_sum = (is8 ? {ph, 4'b0} : 13'(ph)) + 13'(pl);

  // ---- 2b path
  logic signed [6:0] crumb_sum;
  always_comb begin
    crumb_sum = '0;
    for (int i = 0; i < 4; i++) begin
      logic signed [2:0] a2;
      logic signed [1:0] w2;
      logic signed [4:0] p2;
      a2 = is2 ? {sgn & a_i[2*i+1], a_i[2*i+:2]} : '0;
      w2 = is2 ? w_i[2*i+:2] : '0;
      p2 = a2 * w2;
      crumb_sum = crumb_sum + 7'(p2);
    end
  end

  // ---- binary path: sum = 2 * popcount(xnor) - 8
  logic [3:0]        ones;
  logic signed [5:0] bin_sum;
  always_comb begin
    ones = '0;
    for (int i = 0; i < 8; i++) if (is1 && a_i[i] == w_i[i]) ones = ones + 4'd1;
  end
  assign bin_sum = is1 ? $signed({1'b0, ones, 1'b0}) - 6'sd8 : '0;

  assign p_o = nib ? nib_sum : is2 ? 13'(crumb_sum) : 13'(bin_sum);
endmodule
