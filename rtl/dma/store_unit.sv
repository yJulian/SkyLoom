// SPDX-License-Identifier: Apache-2.0
// Store unit: runs REQUANT (through the PPU) and STORE commands in order.
//
// STORE streams buffer beats through a small FIFO into AXI write bursts and
// finishes when all write responses have arrived.
module store_unit
  import pengine_pkg::*;
#(
    parameter int unsigned COLS      = 32,
    parameter int unsigned LANES     = 8,
    parameter int unsigned WORD_W    = 256,
    parameter int unsigned BEAT_W    = 512,
    parameter int unsigned MAX_BURST = 64
) (
    input  logic       clk_i,
    input  logic       rst_ni,

    input  logic       cmd_valid_i,
    output logic       cmd_ready_o,
    input  logic [INSTR_W-1:0] cmd_i,
    output logic       done_o,
    output instr_hdr_t done_hdr_o,
    output logic       idle_o,
    output logic       err_o,

    // accumulator read port
    output logic                       acc_req_o,
    input  logic                       acc_gnt_i,
    output logic                       acc_is_beat_o,
    output logic [15:0]                acc_addr_o,
    input  logic                       acc_valid_i,
    input  logic [COLS-1:0][ACC_W-1:0] acc_row_i,
    input  logic [BEAT_W-1:0]          acc_beat_i,
    // ABUF read port
    output logic              abuf_req_o,
    input  logic              abuf_gnt_i,
    output logic [15:0]       abuf_raddr_o,
    input  logic              abuf_valid_i,
    input  logic [BEAT_W-1:0] abuf_beat_i,
    // ABUF write port of the PPU
    output logic                abuf_we_o,
    output logic [15:0]         abuf_waddr_o,
    output logic [WORD_W-1:0]   abuf_wdata_o,
    output logic [WORD_W/8-1:0] abuf_wbe_o,

    output logic [1:0]        aw_valid_o,
    input  logic [1:0]        aw_ready_i,
    output logic [63:0]       aw_addr_o,
    output logic [7:0]        aw_len_o,
    output logic [1:0]        w_valid_o,
    input  logic [1:0]        w_ready_i,
    output logic [BEAT_W-1:0] w_data_o,
    output logic              w_last_o,
    input  logic [1:0]        b_valid_i,
    output logic [1:0]        b_ready_o,
    input  logic [1:0][1:0]   b_resp_i,
    output logic [1:0]        beat_o
);
  typedef enum logic [1:0] {IDLE, START, RQ, ST} state_e;
  state_e state_q;
  instr_mem_t m;
  instr_rq_t  rq;
  logic [INSTR_W-1:0] cmd_q;
  assign m  = cmd_q;
  assign rq = cmd_q;

  logic rq_done, st_done, is_rq, is_st;
  assign is_rq = m.hdr.op == OP_REQUANT;
  assign is_st = m.hdr.op == OP_STORE && m.len != '0;

  assign cmd_ready_o = state_q == IDLE;
  assign idle_o      = state_q == IDLE;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      state_q <= IDLE;
      done_o  <= 1'b0;
    end else begin
      done_o <= 1'b0;
      unique case (state_q)
        IDLE:  if (cmd_valid_i) state_q <= START;
        START: begin
          state_q <= is_rq ? RQ : is_st ? ST : IDLE;
          done_o  <= !is_rq && !is_st;
        end
        RQ: if (rq_done) begin state_q <= IDLE; done_o <= 1'b1; end
        ST: if (st_done) begin state_q <= IDLE; done_o <= 1'b1; end
      endcase
    end
  always_ff @(posedge clk_i) if (cmd_valid_i && cmd_ready_o) cmd_q <= cmd_i;
  assign done_hdr_o = m.hdr;

  // ----------------------------------------------------------------- REQUANT
  logic ppu_req;
  logic [15:0] ppu_addr;
  ppu #(.COLS(COLS), .LANES(LANES), .WORD_W(WORD_W)) u_ppu (
      .clk_i, .rst_ni, .start_i(state_q == START && is_rq), .cmd_i(rq), .done_o(rq_done),
      .acc_req_o(ppu_req), .acc_gnt_i(acc_gnt_i), .acc_addr_o(ppu_addr),
      .acc_valid_i(acc_valid_i && state_q == RQ), .acc_row_i,
      .abuf_we_o, .abuf_addr_o(abuf_waddr_o), .abuf_data_o(abuf_wdata_o), .abuf_be_o(abuf_wbe_o));

  // ------------------------------------------------------------ STORE: read
  localparam int unsigned FD = 8;
  logic [15:0] rd_cnt;
  logic [3:0] credit;
  logic rd_req, rd_gnt, f_push, f_pop, f_empty, from_acc;
  logic [BEAT_W-1:0] f_data;
  assign from_acc = m.bufsel == BUF_ACC;
  assign rd_req   = state_q == ST && rd_cnt != m.len && credit != '0;
  assign rd_gnt   = rd_req && (from_acc ? acc_gnt_i : abuf_gnt_i);

  assign acc_req_o     = state_q == RQ ? ppu_req : rd_req && from_acc;
  assign acc_is_beat_o = state_q != RQ;
  assign acc_addr_o    = state_q == RQ ? ppu_addr : m.local_addr + rd_cnt;
  assign abuf_req_o    = rd_req && !from_acc;
  assign abuf_raddr_o  = m.local_addr + rd_cnt;

  assign f_push = state_q == ST && (acc_valid_i || abuf_valid_i);
  sync_fifo #(.W(BEAT_W), .DEPTH(FD)) u_data (
      .clk_i, .rst_ni, .push_i(f_push), .data_i(from_acc ? acc_beat_i : abuf_beat_i), .full_o(),
      .pop_i(f_pop), .data_o(f_data), .empty_o(f_empty), .count_o());

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      rd_cnt <= '0;
      credit <= 4'(FD);
    end else begin
      credit <= credit + 4'(f_pop) - 4'(rd_gnt);
      if (state_q == START) rd_cnt <= '0;
      else if (rd_gnt) rd_cnt <= rd_cnt + 1'b1;
    end

  // ------------------------------------------------------------- STORE: AXI
  logic aw_busy, aw_valid, aw_hs, aw_go, l_full, l_empty, w_hs, w_end, b_hs;
  logic [7:0] l_len, w_cnt;
  logic [15:0] open_q;  // bursts without response

  assign aw_go = aw_valid && !l_full;
  assign aw_hs = aw_go && aw_ready_i[m.mem];
  burst_split #(.BEAT_BYTES(BEAT_W / 8), .MAX_BURST(MAX_BURST)) u_split (
      .clk_i, .rst_ni,
      .start_i(state_q == START && is_st), .addr_i(m.ext_addr), .len_i(m.len),
      .busy_o(aw_busy), .valid_o(aw_valid), .ready_i(aw_hs),
      .addr_o(aw_addr_o), .axlen_o(aw_len_o), .last_o());
  sync_fifo #(.W(8), .DEPTH(4)) u_len (
      .clk_i, .rst_ni, .push_i(aw_hs), .data_i(aw_len_o), .full_o(l_full),
      .pop_i(w_end), .data_o(l_len), .empty_o(l_empty), .count_o());

  logic w_valid;
  assign w_valid    = !f_empty && !l_empty;
  assign aw_valid_o = {aw_go && m.mem, aw_go && !m.mem};
  assign w_valid_o  = {w_valid && m.mem, w_valid && !m.mem};
  assign w_data_o   = f_data;
  assign w_last_o   = w_cnt == l_len;
  assign w_hs       = w_valid && w_ready_i[m.mem];
  assign w_end      = w_hs && w_last_o;
  assign f_pop      = w_hs;
  assign b_ready_o  = 2'b11;
  assign b_hs       = b_valid_i[m.mem];
  assign beat_o     = {w_hs && m.mem, w_hs && !m.mem};

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      w_cnt  <= '0;
      open_q <= '0;
      err_o  <= 1'b0;
    end else begin
      if (w_hs) w_cnt <= w_end ? '0 : w_cnt + 1'b1;
      open_q <= open_q + 16'(aw_hs) - 16'(b_hs);
      err_o  <= b_hs && b_resp_i[m.mem][1];
    end
  assign st_done = !aw_busy && open_q == '0;
endmodule
