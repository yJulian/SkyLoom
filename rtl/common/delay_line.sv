// SPDX-License-Identifier: Apache-2.0
// N cycle delay. N = 0 is a wire. Set RST = 1 for control signals.
module delay_line #(
    parameter int unsigned W   = 1,
    parameter int unsigned N   = 1,
    parameter bit          RST = 1'b0
) (
    input  logic         clk_i,
    input  logic         rst_ni,
    input  logic [W-1:0] d_i,
    output logic [W-1:0] q_o
);
  if (N == 0) begin : g_wire
    logic unused;
    assign unused = clk_i ^ rst_ni;
    assign q_o = d_i;
  end else begin : g_reg
    logic [N-1:0][W-1:0] q;
    if (RST) begin : g_rst
      always_ff @(posedge clk_i or negedge rst_ni)
        if (!rst_ni) q <= '0;
        else begin
          q[0] <= d_i;
          for (int i = 1; i < N; i++) q[i] <= q[i-1];
        end
    end else begin : g_norst
      logic unused;
      assign unused = rst_ni;
      always_ff @(posedge clk_i) begin
        q[0] <= d_i;
        for (int i = 1; i < N; i++) q[i] <= q[i-1];
      end
    end
    assign q_o = q[N-1];
  end
endmodule
