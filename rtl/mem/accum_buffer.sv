// SPDX-License-Identifier: Apache-2.0
// Accumulator memory: rows of COLS x 32 bit, two banks selected by the row
// address MSB. Software alternates between the halves so that post-processing
// of one tile overlaps with the computation of the next.
//
//   array port : write / accumulate / (acc << 4) + x / bias + x. Never stalls.
//                The bias vector is an ordinary row; it is fetched through the
//                read port that a plain write leaves idle.
//   load port  : bias values from the DMA; yields to the array.
//   store port : row or beat reads; yields to accumulate reads.
//
// Accumulating into the same row requires a distance of 4 cycles, which the
// execute unit guarantees.
module accum_buffer
  import pengine_pkg::*;
#(
    parameter int unsigned COLS   = 32,
    parameter int unsigned ROWS_D = 256,
    parameter int unsigned BEAT_W = 512
) (
    input  logic clk_i,
    input  logic rst_ni,

    input  logic                        res_valid_i,
    input  logic [15:0]                 res_addr_i,
    input  logic                        res_acc_i,
    input  logic                        res_shl4_i,
    input  logic                        res_bias_i,
    input  logic [15:0]                 res_bias_addr_i,
    input  logic [COLS-1:0][PSUM_W-1:0] res_data_i,

    input  logic              ld_valid_i,
    output logic              ld_ready_o,
    input  logic [15:0]       ld_addr_i,   // beats
    input  logic [BEAT_W-1:0] ld_data_i,

    input  logic                       st_req_i,
    output logic                       st_gnt_o,
    input  logic                       st_is_beat_i,
    input  logic [15:0]                st_addr_i,
    output logic                       st_valid_o,  // two cycles after grant
    output logic [COLS-1:0][ACC_W-1:0] st_row_o,
    output logic [BEAT_W-1:0]          st_beat_o
);
  localparam int unsigned ROW_W    = COLS * ACC_W;
  localparam int unsigned LINE_W   = ROW_W > BEAT_W ? ROW_W : BEAT_W;
  localparam int unsigned RAW      = $clog2(ROWS_D);                    // row address bits
  localparam int unsigned BAW      = $clog2(ROWS_D * ROW_W / BEAT_W);   // beat address bits
  localparam logic [15:0] ROW_MASK = 16'(ROWS_D / 2 - 1);
  localparam logic [15:0] BEAT_MASK = 16'(ROWS_D / 2 * ROW_W / BEAT_W - 1);

  // ---- read-modify-write pipeline: s0 read, s1 wait, s2 add, s3 write
  logic s1_v, s2_v, s3_v, s1_a, s2_a, s1_s, s2_s;
  logic [15:0] s1_addr, s2_addr, s3_addr;
  logic [COLS-1:0][PSUM_W-1:0] s1_d, s2_d;
  logic [COLS-1:0][ACC_W-1:0] s2_sum, s3_d, rmw_row;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {s1_v, s2_v, s3_v} <= '0;
    else {s1_v, s2_v, s3_v} <= {res_valid_i, s1_v, s2_v};

  always_ff @(posedge clk_i) begin
    if (res_valid_i) begin
      s1_a    <= res_acc_i || res_bias_i;
      s1_s    <= res_shl4_i;
      s1_addr <= res_addr_i;
      s1_d    <= res_data_i;
    end
    if (s1_v) begin
      s2_a    <= s1_a;
      s2_s    <= s1_s;
      s2_addr <= s1_addr;
      s2_d    <= s1_d;
    end
    if (s2_v) begin
      s3_addr <= s2_addr;
      s3_d    <= s2_sum;
    end
  end

  for (genvar c = 0; c < COLS; c++) begin : g_add
    logic signed [ACC_W-1:0] base;
    assign base = s2_s ? {rmw_row[c][ACC_W-5:0], 4'b0} : s2_a ? rmw_row[c] : '0;
    assign s2_sum[c] = base + ACC_W'($signed(s2_d[c]));
  end

  // ---- banks
  logic [1:0] rmw_rd, st_hit, ld_hit, wr_res;
  logic [1:0][ROW_W-1:0] row_q;
  logic [1:0][BEAT_W-1:0] beat_q;
  logic [15:0] rmw_addr;
  logic rmw_need, st_bank, ld_bank, sel_s1, sel_s2, st_v1, st_v2, st_b1, st_b2;

  assign rmw_need = res_valid_i && (res_acc_i || res_shl4_i || res_bias_i);
  assign rmw_addr = res_bias_i ? res_bias_addr_i : res_addr_i;
  assign st_bank  = st_is_beat_i ? st_addr_i[BAW-1] : st_addr_i[RAW-1];
  assign ld_bank  = ld_addr_i[BAW-1];

  for (genvar b = 0; b < 2; b++) begin : g_bank
    assign rmw_rd[b] = rmw_need && rmw_addr[RAW-1] == 1'(b);
    assign st_hit[b] = st_req_i && st_bank == 1'(b) && !rmw_rd[b];
    assign wr_res[b] = s3_v && s3_addr[RAW-1] == 1'(b);
    assign ld_hit[b] = ld_valid_i && ld_bank == 1'(b) && !wr_res[b];
    spm_bank #(.WORD_W(ROW_W), .BEAT_W(BEAT_W), .WORDS(ROWS_D / 2)) u_bank (
        .clk_i,
        .wr_i        (wr_res[b] || ld_hit[b]),
        .wr_is_beat_i(!wr_res[b]),
        .wr_addr_i   (wr_res[b] ? s3_addr & ROW_MASK : ld_addr_i & BEAT_MASK),
        .wr_data_i   (wr_res[b] ? LINE_W'(s3_d) : LINE_W'(ld_data_i)),
        .wr_be_i     ('1),
        .rd_i        (rmw_rd[b] || st_hit[b]),
        .rd_is_beat_i(!rmw_rd[b] && st_is_beat_i),
        .rd_addr_i   (rmw_rd[b] ? rmw_addr & ROW_MASK
                                : st_addr_i & (st_is_beat_i ? BEAT_MASK : ROW_MASK)),
        .rd_word_o   (row_q[b]),
        .rd_beat_o   (beat_q[b])
    );
  end

  assign ld_ready_o = |ld_hit;
  assign st_gnt_o   = |st_hit;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {st_v1, st_v2} <= '0;
    else {st_v1, st_v2} <= {st_gnt_o, st_v1};
  always_ff @(posedge clk_i) begin
    sel_s1 <= rmw_addr[RAW-1];
    sel_s2 <= sel_s1;
    st_b1  <= st_bank;
    st_b2  <= st_b1;
  end

  assign rmw_row    = row_q[sel_s2];
  assign st_valid_o = st_v2;
  assign st_row_o   = row_q[st_b2];
  assign st_beat_o  = beat_q[st_b2];
endmodule
