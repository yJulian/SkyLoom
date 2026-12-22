// SPDX-License-Identifier: Apache-2.0
// Post-processing unit: 32 bit accumulator rows -> quantised activations.
//
//   y = clamp((x * mult + 2^(shift-1)) >> shift)
//
// Clamping to an unsigned range implements ReLU. A row of COLS values is
// serialised over LANES requantisers and packed into COLS * bits, which are
// written to sub-word position `slot` of the ABUF word. The output layout is
// exactly the WS input layout, so layers can be chained without external
// memory traffic.
module ppu
  import pengine_pkg::*;
#(
    parameter int unsigned COLS   = 32,
    parameter int unsigned LANES  = 8,
    parameter int unsigned WORD_W = 256   // ABUF word
) (
    input  logic      clk_i,
    input  logic      rst_ni,

    input  logic      start_i,   // cmd_i stays stable until done_o
    input  instr_rq_t cmd_i,
    output logic      done_o,

    output logic                       acc_req_o,
    input  logic                       acc_gnt_i,
    output logic [15:0]                acc_addr_o,
    input  logic                       acc_valid_i,
    input  logic [COLS-1:0][ACC_W-1:0] acc_row_i,

    output logic                abuf_we_o,
    output logic [15:0]         abuf_addr_o,
    output logic [WORD_W-1:0]   abuf_data_o,
    output logic [WORD_W/8-1:0] abuf_be_o
);
  localparam int unsigned STEPS = COLS / LANES;
  localparam int unsigned SW    = STEPS > 1 ? $clog2(STEPS) : 1;

  logic busy_q;
  logic [15:0] rd_cnt, wr_cnt;
  logic [1:0] credit;  // free entries of the row FIFO

  // ------------------------------------------------------------- row fetch
  logic row_pop, row_empty;
  logic [COLS-1:0][ACC_W-1:0] row;
  sync_fifo #(.W(COLS * ACC_W), .DEPTH(2)) u_rows (
      .clk_i, .rst_ni, .push_i(acc_valid_i), .data_i(acc_row_i), .full_o(),
      .pop_i(row_pop), .data_o(row), .empty_o(row_empty), .count_o());

  assign acc_req_o  = busy_q && rd_cnt != cmd_i.nrows && credit != '0;
  assign acc_addr_o = cmd_i.acc_addr + rd_cnt;

  // ------------------------------------------------------------- serialiser
  logic [SW-1:0] step_q;
  logic step_last;
  assign step_last = step_q == SW'(STEPS - 1);
  assign row_pop   = !row_empty && step_last;

  logic wr_last;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      busy_q <= 1'b0;
      rd_cnt <= '0;
      wr_cnt <= '0;
      credit <= 2'd2;
      step_q <= '0;
      done_o <= 1'b0;
    end else begin
      done_o <= 1'b0;
      credit <= credit + 2'(row_pop) - 2'(acc_req_o && acc_gnt_i);
      if (acc_req_o && acc_gnt_i) rd_cnt <= rd_cnt + 1'b1;
      if (!row_empty) step_q <= step_last ? '0 : step_q + 1'b1;
      if (abuf_we_o) wr_cnt <= wr_cnt + 1'b1;
      if (start_i) begin
        rd_cnt <= '0;
        wr_cnt <= '0;
        busy_q <= cmd_i.nrows != '0;
        done_o <= cmd_i.nrows == '0;
      end else if (wr_last) begin
        busy_q <= 1'b0;
        done_o <= 1'b1;
      end
    end

  // ----------------------------------------------- five stage requant lanes
  localparam int unsigned STAGES = 5;
  logic [STAGES-1:0] v_q, l_q;  // valid and last step at the output of each stage
  logic v_out, l_out;
  logic [LANES-1:0][7:0] y;
  assign v_out = v_q[STAGES-1];
  assign l_out = l_q[STAGES-1];
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {v_q, l_q} <= '0;
    else begin
      v_q <= {v_q[STAGES-2:0], !row_empty};
      l_q <= {l_q[STAGES-2:0], step_last};
    end

  for (genvar i = 0; i < LANES; i++) begin : g_lane
    ppu_lane u_lane (
        .clk_i, .en_i({v_q[STAGES-2:0], !row_empty}),
        .prec_i(cmd_i.prec), .unsigned_i(cmd_i.out_unsigned),
        .mult_i(cmd_i.mult), .shift_i(cmd_i.shift),
        .x_i(row[32'(step_q) * LANES + i]), .y_o(y[i]));
  end

  // -------------------------------------------------------------- pack
  logic [LANES*8-1:0] grp;  // packed bits of one step
  logic [COLS*8-1:0] acc_q, acc_d;
  logic [SW-1:0] pk_q;
  always_comb begin
    grp = '0;
    for (int i = 0; i < LANES; i++)
      unique case (cmd_i.prec)
        PREC_A8W4: grp[8*i+:8] = y[i];
        PREC_A4W4: grp[4*i+:4] = y[i][3:0];
        PREC_A2W2: grp[2*i+:2] = y[i][1:0];
        default:   grp[i]      = y[i][0];
      endcase
    acc_d = (pk_q == '0 ? '0 : acc_q) |
            ((COLS*8)'(grp) << ((32'(pk_q) * LANES * 8) >> cmd_i.prec));
  end

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      pk_q      <= '0;
      abuf_we_o <= 1'b0;
    end else begin
      abuf_we_o <= v_out && l_out;
      if (v_out) pk_q <= l_out ? '0 : pk_q + 1'b1;
    end
  always_ff @(posedge clk_i) if (v_out) acc_q <= acc_d;

  // byte offset of the slot: slot * COLS * bits / 8
  logic [31:0] row_bytes, offs;
  assign row_bytes   = COLS >> cmd_i.prec;
  assign offs        = 32'(cmd_i.slot) * row_bytes;
  assign abuf_addr_o = cmd_i.abuf_addr + wr_cnt;
  assign abuf_data_o = WORD_W'(acc_q) << (offs * 8);
  assign abuf_be_o   = ~({(WORD_W/8){1'b1}} << row_bytes) << offs;
  assign wr_last     = abuf_we_o && wr_cnt == cmd_i.nrows - 16'd1;

`ifndef SYNTHESIS
  always_ff @(posedge clk_i)
    if (rst_ni && start_i) assert (row_bytes != 0) else $error("COLS too small for this precision");
`endif
  logic unused;
  assign unused = ^{cmd_i.hdr, cmd_i.rsvd0, cmd_i.rsvd1, cmd_i.rsvd2};
endmodule
