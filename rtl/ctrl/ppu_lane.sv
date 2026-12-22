// SPDX-License-Identifier: Apache-2.0
// One requantiser with five pipeline stages: partial products, sum, shift, round,
// clamp. The command inputs are stable while data is in flight.
module ppu_lane
  import pengine_pkg::*;
(
    input  logic        clk_i,
    input  logic [4:0]  en_i,    // one enable per stage
    input  logic [1:0]  prec_i,
    input  logic        unsigned_i,
    input  logic [15:0] mult_i,
    input  logic [5:0]  shift_i,
    input  logic signed [ACC_W-1:0] x_i,
    output logic [7:0]  y_o
);
  logic signed [8:0] hi, lo;
  always_comb begin
    unique case (prec_i)
      PREC_A8W4: {hi, lo} = unsigned_i ? {9'sd255, 9'sd0} : {9'sd127, -9'sd128};
      PREC_A4W4: {hi, lo} = unsigned_i ? {9'sd15, 9'sd0} : {9'sd7, -9'sd8};
      default:   {hi, lo} = unsigned_i ? {9'sd3, 9'sd0} : {9'sd1, -9'sd2};
    endcase
  end

  logic signed [40:0] part_lo, part_hi;
  logic signed [48:0] prod, scaled;
  logic signed [49:0] rnd;

  always_ff @(posedge clk_i) begin
    if (en_i[0]) begin
      part_lo <= x_i * $signed({1'b0, mult_i[7:0]});
      part_hi <= x_i * $signed({1'b0, mult_i[15:8]});
    end
    if (en_i[1]) prod <= 49'(part_lo) + (49'(part_hi) <<< 8);
    // keep the last bit shifted out: adding it rounds half up
    if (en_i[2]) rnd <= $signed({prod, 1'b0}) >>> shift_i;
    if (en_i[3]) scaled <= 49'((rnd + 50'sd1) >>> 1);
    if (en_i[4]) begin
      if (prec_i == PREC_A1W1) y_o <= {7'b0, ~scaled[48]};
      else if (scaled > 49'(hi)) y_o <= hi[7:0];
      else if (scaled < 49'(lo)) y_o <= lo[7:0];
      else y_o <= scaled[7:0];
    end
  end
endmodule
