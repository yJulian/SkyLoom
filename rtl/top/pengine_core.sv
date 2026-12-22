// SPDX-License-Identifier: Apache-2.0
// PEngine core: everything except the host interface.
//
// Bus pairs are indexed [0] = host memory, [1] = HBM.
module pengine_core
  import pengine_pkg::*;
#(
    parameter int unsigned ROWS       = 32,
    parameter int unsigned COLS       = 32,
    parameter int unsigned TILE_R     = 4,
    parameter int unsigned TILE_C     = 4,
    parameter int unsigned BEAT_W     = 512,
    parameter int unsigned ABUF_WORDS = 1024,  // x ROWS bytes
    parameter int unsigned WBUF_WORDS = 2048,  // x COLS bytes
    parameter int unsigned ACC_ROWS   = 256,   // x COLS x 4 bytes
    parameter int unsigned PPU_LANES  = COLS,
    parameter int unsigned MAX_BURST  = 64
) (
    input  logic clk_i,
    input  logic rst_ni,
    output logic irq_o,

    input  logic [11:0] s_awaddr,
    input  logic        s_awvalid,
    output logic        s_awready,
    input  logic [31:0] s_wdata,
    input  logic [3:0]  s_wstrb,
    input  logic        s_wvalid,
    output logic        s_wready,
    output logic [1:0]  s_bresp,
    output logic        s_bvalid,
    input  logic        s_bready,
    input  logic [11:0] s_araddr,
    input  logic        s_arvalid,
    output logic        s_arready,
    output logic [31:0] s_rdata,
    output logic [1:0]  s_rresp,
    output logic        s_rvalid,
    input  logic        s_rready,

    output logic [1:0]             ar_valid_o,
    input  logic [1:0]             ar_ready_i,
    output logic [63:0]            ar_addr_o,
    output logic [7:0]             ar_len_o,
    input  logic [1:0]             r_valid_i,
    output logic [1:0]             r_ready_o,
    input  logic [1:0][BEAT_W-1:0] r_data_i,
    input  logic [1:0][1:0]        r_resp_i,
    output logic [1:0]             aw_valid_o,
    input  logic [1:0]             aw_ready_i,
    output logic [63:0]            aw_addr_o,
    output logic [7:0]             aw_len_o,
    output logic [1:0]             w_valid_o,
    input  logic [1:0]             w_ready_i,
    output logic [BEAT_W-1:0]      w_data_o,
    output logic                   w_last_o,
    input  logic [1:0]             b_valid_i,
    output logic [1:0]             b_ready_o,
    input  logic [1:0][1:0]        b_resp_i
);
  localparam int unsigned AWORD_W = ROWS * CONT_W;
  localparam int unsigned WWORD_W = COLS * CONT_W;
  localparam int unsigned ALINE_W = AWORD_W > BEAT_W ? AWORD_W : BEAT_W;
  localparam int unsigned WLINE_W = WWORD_W > BEAT_W ? WWORD_W : BEAT_W;

  // ----------------------------------------------------------- control plane
  logic push, bad_op, busy, irq_ev, ld_err, st_err;
  logic [INSTR_W-1:0] instr;
  logic [7:0] q_free;
  logic [31:0] retired;
  logic [2:0] u_valid, u_ready, u_done, u_idle;
  logic [2:0][INSTR_W-1:0] u_instr;
  instr_hdr_t [2:0] u_hdr;
  logic [N_PERF-1:0] perf;
  logic [1:0] rd_beat, wr_beat;
  logic a_valid;

  csr_axil #(
      .CONFIG0({16'(COLS), 16'(ROWS)}),
      .CONFIG1({8'($clog2(BEAT_W / 8)), 8'($clog2(ACC_ROWS)), 8'($clog2(WBUF_WORDS)),
                8'($clog2(ABUF_WORDS))})
  ) u_csr (
      .clk_i, .rst_ni,
      .s_awaddr, .s_awvalid, .s_awready, .s_wdata, .s_wstrb, .s_wvalid, .s_wready,
      .s_bresp, .s_bvalid, .s_bready, .s_araddr, .s_arvalid, .s_arready,
      .s_rdata, .s_rresp, .s_rvalid, .s_rready,
      .push_o(push), .instr_o(instr), .free_i(q_free), .busy_i(busy), .retired_i(retired),
      .irq_i(irq_ev), .bad_op_i(bad_op), .bus_err_i(ld_err | st_err), .perf_i(perf), .irq_o);

  dispatcher u_disp (
      .clk_i, .rst_ni, .push_i(push), .instr_i(instr), .free_o(q_free), .bad_op_o(bad_op),
      .u_valid_o(u_valid), .u_ready_i(u_ready), .u_instr_o(u_instr),
      .done_i(u_done), .done_hdr_i(u_hdr), .irq_o(irq_ev), .busy_o(busy), .retired_o(retired));

  always_comb begin
    perf                  = '0;
    perf[PERF_CYCLES]     = busy;
    perf[PERF_ARRAY]      = a_valid;
    perf[PERF_RD_HOST]    = rd_beat[0];
    perf[PERF_RD_HBM]     = rd_beat[1];
    perf[PERF_WR_HOST]    = wr_beat[0];
    perf[PERF_WR_HBM]     = wr_beat[1];
    perf[PERF_LOAD_BUSY]  = !u_idle[UNIT_LOAD];
    perf[PERF_STORE_BUSY] = !u_idle[UNIT_STORE];
  end

  // -------------------------------------------------------------------- load
  logic [2:0] lb_valid, lb_ready;
  logic [15:0] lb_addr;
  logic [BEAT_W-1:0] lb_data;
  load_unit #(.BEAT_W(BEAT_W), .MAX_BURST(MAX_BURST)) u_load (
      .clk_i, .rst_ni,
      .cmd_valid_i(u_valid[UNIT_LOAD]), .cmd_ready_o(u_ready[UNIT_LOAD]),
      .cmd_i(u_instr[UNIT_LOAD]), .done_o(u_done[UNIT_LOAD]), .done_hdr_o(u_hdr[UNIT_LOAD]),
      .idle_o(u_idle[UNIT_LOAD]), .err_o(ld_err),
      .ar_valid_o, .ar_ready_i, .ar_addr_o, .ar_len_o,
      .r_valid_i, .r_ready_o, .r_data_i, .r_resp_i,
      .buf_valid_o(lb_valid), .buf_ready_i(lb_ready), .buf_addr_o(lb_addr), .buf_data_o(lb_data),
      .beat_o(rd_beat));

  // ------------------------------------------------------- activation buffer
  // write: PPU before DMA, read: array before DMA
  logic ex_ard, pp_we, sa_req, sa_gnt, sa_v1, sa_valid;
  logic [15:0] ex_aaddr, pp_addr, sa_addr;
  logic [AWORD_W-1:0] pp_data, a_word;
  logic [AWORD_W/8-1:0] pp_be;
  logic [BEAT_W-1:0] a_beat;
  assign lb_ready[BUF_ABUF] = !pp_we;
  assign sa_gnt             = sa_req && !ex_ard;
  spm_bank #(.WORD_W(AWORD_W), .BEAT_W(BEAT_W), .WORDS(ABUF_WORDS)) u_abuf (
      .clk_i,
      .wr_i(pp_we || lb_valid[BUF_ABUF]), .wr_is_beat_i(!pp_we),
      .wr_addr_i(pp_we ? pp_addr : lb_addr),
      .wr_data_i(pp_we ? ALINE_W'(pp_data) : ALINE_W'(lb_data)),
      .wr_be_i(pp_we ? (ALINE_W / 8)'(pp_be) : '1),
      .rd_i(ex_ard || sa_req), .rd_is_beat_i(!ex_ard), .rd_addr_i(ex_ard ? ex_aaddr : sa_addr),
      .rd_word_o(a_word), .rd_beat_o(a_beat));
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {sa_v1, sa_valid} <= '0;
    else {sa_v1, sa_valid} <= {sa_gnt, sa_v1};

  // ----------------------------------------------------------- weight buffer
  logic ex_wrd;
  logic [15:0] ex_waddr;
  logic [WWORD_W-1:0] w_word;
  assign lb_ready[BUF_WBUF] = 1'b1;
  spm_bank #(.WORD_W(WWORD_W), .BEAT_W(BEAT_W), .WORDS(WBUF_WORDS)) u_wbuf (
      .clk_i,
      .wr_i(lb_valid[BUF_WBUF]), .wr_is_beat_i(1'b1), .wr_addr_i(lb_addr),
      .wr_data_i(WLINE_W'(lb_data)), .wr_be_i('1),
      .rd_i(ex_wrd), .rd_is_beat_i(1'b0), .rd_addr_i(ex_waddr),
      .rd_word_o(w_word), .rd_beat_o());

  // ------------------------------------------------------------ execute unit
  logic cfg_ws, cfg_uns, a_first, swap, w_load, drain_start, res_valid;
  logic [1:0] cfg_prec;
  logic [COLS-1:0][PSUM_W-1:0] res;
  logic ac_valid, ac_acc, ac_shl4, ac_bias;
  logic [15:0] ac_addr, ac_baddr;
  exec_unit #(.ROWS(ROWS)) u_exec (
      .clk_i, .rst_ni,
      .cmd_valid_i(u_valid[UNIT_EXEC]), .cmd_ready_o(u_ready[UNIT_EXEC]),
      .cmd_i(u_instr[UNIT_EXEC]), .done_o(u_done[UNIT_EXEC]), .done_hdr_o(u_hdr[UNIT_EXEC]),
      .idle_o(u_idle[UNIT_EXEC]),
      .abuf_rd_o(ex_ard), .abuf_addr_o(ex_aaddr), .wbuf_rd_o(ex_wrd), .wbuf_addr_o(ex_waddr),
      .cfg_ws_o(cfg_ws), .cfg_prec_o(cfg_prec), .cfg_a_unsigned_o(cfg_uns),
      .a_valid_o(a_valid), .a_first_o(a_first), .swap_o(swap), .w_load_o(w_load),
      .drain_start_o(drain_start), .res_valid_i(res_valid),
      .acc_valid_o(ac_valid), .acc_addr_o(ac_addr), .acc_acc_o(ac_acc), .acc_shl4_o(ac_shl4),
      .acc_bias_o(ac_bias), .acc_bias_addr_o(ac_baddr));

  systolic_array #(.ROWS(ROWS), .COLS(COLS), .TILE_R(TILE_R), .TILE_C(TILE_C)) u_array (
      .clk_i, .rst_ni,
      .cfg_ws_i(cfg_ws), .cfg_prec_i(cfg_prec), .cfg_a_unsigned_i(cfg_uns),
      .a_i(a_word), .a_valid_i(a_valid), .a_first_i(a_first), .swap_i(swap),
      .w_i(w_word), .w_load_i(w_load), .drain_start_i(drain_start),
      .res_valid_o(res_valid), .res_o(res));

  // ------------------------------------------------------------- accumulator
  logic sc_req, sc_gnt, sc_beat, sc_valid;
  logic [15:0] sc_addr;
  logic [COLS-1:0][ACC_W-1:0] acc_row;
  logic [BEAT_W-1:0] acc_beat;
  accum_buffer #(.COLS(COLS), .ROWS_D(ACC_ROWS), .BEAT_W(BEAT_W)) u_acc (
      .clk_i, .rst_ni,
      .res_valid_i(ac_valid), .res_addr_i(ac_addr), .res_acc_i(ac_acc), .res_shl4_i(ac_shl4),
      .res_bias_i(ac_bias), .res_bias_addr_i(ac_baddr), .res_data_i(res),
      .ld_valid_i(lb_valid[BUF_ACC]), .ld_ready_o(lb_ready[BUF_ACC]), .ld_addr_i(lb_addr),
      .ld_data_i(lb_data),
      .st_req_i(sc_req), .st_gnt_o(sc_gnt), .st_is_beat_i(sc_beat), .st_addr_i(sc_addr),
      .st_valid_o(sc_valid), .st_row_o(acc_row), .st_beat_o(acc_beat));

  // ---------------------------------------------------- store unit incl. PPU
  store_unit #(.COLS(COLS), .LANES(PPU_LANES), .WORD_W(AWORD_W), .BEAT_W(BEAT_W),
               .MAX_BURST(MAX_BURST)) u_store (
      .clk_i, .rst_ni,
      .cmd_valid_i(u_valid[UNIT_STORE]), .cmd_ready_o(u_ready[UNIT_STORE]),
      .cmd_i(u_instr[UNIT_STORE]), .done_o(u_done[UNIT_STORE]), .done_hdr_o(u_hdr[UNIT_STORE]),
      .idle_o(u_idle[UNIT_STORE]), .err_o(st_err),
      .acc_req_o(sc_req), .acc_gnt_i(sc_gnt), .acc_is_beat_o(sc_beat), .acc_addr_o(sc_addr),
      .acc_valid_i(sc_valid), .acc_row_i(acc_row), .acc_beat_i(acc_beat),
      .abuf_req_o(sa_req), .abuf_gnt_i(sa_gnt), .abuf_raddr_o(sa_addr),
      .abuf_valid_i(sa_valid), .abuf_beat_i(a_beat),
      .abuf_we_o(pp_we), .abuf_waddr_o(pp_addr), .abuf_wdata_o(pp_data), .abuf_wbe_o(pp_be),
      .aw_valid_o, .aw_ready_i, .aw_addr_o, .aw_len_o,
      .w_valid_o, .w_ready_i, .w_data_o, .w_last_o, .b_valid_i, .b_ready_o, .b_resp_i,
      .beat_o(wr_beat));
endmodule
