// SPDX-License-Identifier: Apache-2.0
// One requantiser: multiply, round and shift, clamp. Three pipeline stages.
module ppu_lane
  import pengine_pkg::*;
(
    input  logic        clk_i,
    input  logic        en1_i,
    input  logic        en2_i,
    input  logic        en3_i,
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

  logic signed [48:0] prod, scaled;
  logic signed [49:0] rnd;
  // adding the last bit shifted out rounds half up
  assign rnd = $signed({prod, 1'b0}) >>> shift_i;

  always_ff @(posedge clk_i) begin
    if (en1_i) prod <= x_i * $signed({1'b0, mult_i});
    if (en2_i) scaled <= 49'((rnd + 50'sd1) >>> 1);
    if (en3_i) begin
      if (prec_i == PREC_A1W1) y_o <= {7'b0, ~scaled[48]};
      else if (scaled > 49'(hi)) y_o <= hi[7:0];
      else if (scaled < 49'(lo)) y_o <= lo[7:0];
      else y_o <= scaled[7:0];
    end
  end
endmodule
