// SPDX-License-Identifier: Apache-2.0
// Execute unit: sequences buffer reads and array control for EXEC commands.
//
// Two overlapping stages hide the weight load of the WS dataflow:
//   P (prepare): token handling, array configuration, shadow weight load
//   S (stream) : weight swap, operand streaming, OS flush and drain
// A small FIFO describes the tiles in flight and turns the result rows that
// leave the array into accumulator writes.
module exec_unit
  import pengine_pkg::*;
#(
    parameter int unsigned ROWS = 32
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        cmd_valid_i,
    output logic        cmd_ready_o,
    input  instr_exec_t cmd_i,

    // completion: token push and irq flags of the finished command
    output logic        done_o,
    output instr_hdr_t  done_hdr_o,
    output logic        idle_o,

    output logic        abuf_rd_o,
    output logic [15:0] abuf_addr_o,
    output logic        wbuf_rd_o,
    output logic [15:0] wbuf_addr_o,

    // array control, aligned with the buffer read data
    output logic        cfg_ws_o,
    output logic [1:0]  cfg_prec_o,
    output logic        cfg_a_unsigned_o,
    output logic        a_valid_o,
    output logic        a_first_o,
    output logic        swap_o,
    output logic        w_load_o,
    output logic        drain_start_o,

    input  logic        res_valid_i,
    output logic        acc_valid_o,
    output logic [15:0] acc_addr_o,
    output logic        acc_acc_o,
    output logic        acc_shl4_o,
    output logic        acc_bias_o,
    output logic [15:0] acc_bias_addr_o
);
  localparam int unsigned RD_LAT  = 2;
  localparam int unsigned MIN_GAP = 4;  // accumulator read-modify-write distance
  localparam int unsigned CW = $clog2(ROWS) + 1;

  // ----------------------------------------------------------------- stage P
  typedef enum logic [1:0] {P_IDLE, P_CFG, P_LOAD, P_READY} p_state_e;
  p_state_e p_q;
  instr_exec_t p_cmd;
  logic [CW-1:0] p_cnt, swap_cnt;
  logic p_nop, s_accept, s_ready, inflight_empty, inflight_full, cfg_match, arr_idle;
  logic ws_q, uns_q;
  logic [1:0] prec_q;

  assign cmd_ready_o = p_q == P_IDLE;
  assign p_nop       = p_cmd.hdr.op != OP_EXEC || p_cmd.len == '0;
  assign cfg_match   = ws_q == p_cmd.ws && prec_q == p_cmd.prec && uns_q == p_cmd.a_unsigned;
  assign s_accept    = p_q == P_READY && s_ready && !inflight_full;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      p_q    <= P_IDLE;
      p_cnt  <= '0;
      ws_q   <= 1'b0;
      uns_q  <= 1'b0;
      prec_q <= '0;
    end else
      unique case (p_q)
        P_IDLE: if (cmd_valid_i) p_q <= P_CFG;
        P_CFG: begin
          p_cnt <= '0;
          if (p_nop) p_q <= P_READY;
          else if (cfg_match || arr_idle) begin
            // configuration only changes while nothing is in flight
            ws_q   <= p_cmd.ws;
            prec_q <= p_cmd.prec;
            uns_q  <= p_cmd.a_unsigned;
            if (!p_cmd.ws || p_cmd.keep_w) p_q <= P_READY;
            else if (swap_cnt == '0) p_q <= P_LOAD;
          end
        end
        P_LOAD: begin
          p_cnt <= p_cnt + 1'b1;
          if (p_cnt == CW'(ROWS - 1)) p_q <= P_READY;
        end
        P_READY: if (s_accept) p_q <= P_IDLE;
      endcase

  always_ff @(posedge clk_i) if (cmd_valid_i && cmd_ready_o) p_cmd <= cmd_i;

  // ----------------------------------------------------------------- stage S
  typedef enum logic [1:0] {S_IDLE, S_STREAM, S_FLUSH} s_state_e;
  s_state_e s_q;
  logic s_ws;
  logic [15:0] s_len, s_cnt, s_aaddr, s_waddr;
  logic [CW-1:0] f_cnt;
  logic [2:0] gap_q;
  logic s_last, f_last, drain_q, swap_now;

  assign s_last  = s_cnt == s_len - 16'd1;
  assign f_last  = f_cnt == CW'(ROWS - 2);
  assign s_ready = (s_q == S_IDLE || (s_q == S_STREAM && s_ws && s_last) ||
                    (s_q == S_FLUSH && f_last)) && gap_q == '0;
  assign swap_now = s_accept && !p_nop && p_cmd.ws && !p_cmd.keep_w;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      s_q      <= S_IDLE;
      s_cnt    <= '0;
      f_cnt    <= '0;
      gap_q    <= '0;
      swap_cnt <= '0;
      drain_q  <= 1'b0;
    end else begin
      drain_q <= 1'b0;
      if (gap_q != '0) gap_q <= gap_q - 1'b1;
      if (swap_now) swap_cnt <= CW'(ROWS - 1);
      else if (swap_cnt != '0) swap_cnt <= swap_cnt - 1'b1;

      unique case (s_q)
        S_STREAM: begin
          s_cnt <= s_cnt + 1'b1;
          if (s_last) s_q <= s_ws ? S_IDLE : S_FLUSH;
          f_cnt <= '0;
        end
        S_FLUSH: begin
          f_cnt <= f_cnt + 1'b1;
          if (f_last) begin
            s_q     <= S_IDLE;
            drain_q <= 1'b1;
          end
        end
        default: ;
      endcase
      if (s_accept && !p_nop) begin
        s_q   <= S_STREAM;
        s_cnt <= '0;
        gap_q <= 3'(MIN_GAP - 1);
      end
    end

  always_ff @(posedge clk_i)
    if (s_accept) begin
      s_ws    <= p_cmd.ws;
      s_len   <= p_cmd.len;
      s_aaddr <= p_cmd.abuf_addr;
      s_waddr <= p_cmd.wbuf_addr;
    end

  assign abuf_rd_o   = s_q == S_STREAM;
  assign abuf_addr_o = s_aaddr + s_cnt;
  assign wbuf_rd_o   = p_q == P_LOAD || (s_q == S_STREAM && !s_ws);
  assign wbuf_addr_o = p_q == P_LOAD ? p_cmd.wbuf_addr + 16'(ROWS - 1) - 16'(p_cnt)
                                     : s_waddr + s_cnt;

  delay_line #(.W(5), .N(RD_LAT), .RST(1'b1)) u_ctl (
      .clk_i, .rst_ni,
      .d_i({abuf_rd_o, abuf_rd_o && s_cnt == '0, swap_now, p_q == P_LOAD, drain_q}),
      .q_o({a_valid_o, a_first_o, swap_o, w_load_o, drain_start_o})
  );
  assign cfg_ws_o         = ws_q;
  assign cfg_prec_o       = prec_q;
  assign cfg_a_unsigned_o = uns_q;

  // --------------------------------------------------------- tiles in flight
  typedef struct packed {
    instr_hdr_t  hdr;
    logic        nop, ws, acc, shl4, bias;
    logic [15:0] base, len, nrows, bias_addr;
  } tile_t;
  tile_t t_in, t;
  logic t_pop, row_en, r_last;
  logic [15:0] r_cnt, row;

  assign t_in = '{hdr: p_cmd.hdr, nop: p_nop, ws: p_cmd.ws, acc: p_cmd.accumulate,
                  shl4: p_cmd.acc_shl4, base: p_cmd.acc_addr, len: p_cmd.len,
                  nrows: p_cmd.nrows, bias: p_cmd.bias, bias_addr: p_cmd.bias_addr};
  sync_fifo #(.W($bits(tile_t)), .DEPTH(8)) u_inflight (
      .clk_i, .rst_ni, .push_i(s_accept), .data_i(t_in), .full_o(inflight_full),
      .pop_i(t_pop), .data_o(t), .empty_o(inflight_empty), .count_o());

  // OS rows leave bottom first
  assign row    = t.ws ? r_cnt : 16'(ROWS - 1) - r_cnt;
  assign row_en = t.ws || row < t.nrows;
  assign r_last = r_cnt == (t.ws ? t.len : 16'(ROWS)) - 16'd1;
  assign t_pop  = !inflight_empty && (t.nop || (res_valid_i && r_last));

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) r_cnt <= '0;
    else if (t_pop) r_cnt <= '0;
    else if (res_valid_i) r_cnt <= r_cnt + 1'b1;

  assign acc_valid_o = res_valid_i && row_en;
  assign acc_addr_o  = t.base + row;
  assign acc_acc_o   = t.acc;
  assign acc_shl4_o  = t.shl4;
  assign acc_bias_o  = t.bias;
  assign acc_bias_addr_o = t.bias_addr;

  // report completion once the accumulator write is visible to readers
  delay_line #(.W(1), .N(4), .RST(1'b1)) u_done_v (
      .clk_i, .rst_ni, .d_i(t_pop), .q_o(done_o));
  delay_line #(.W($bits(instr_hdr_t)), .N(4)) u_done_h (
      .clk_i, .rst_ni, .d_i(t.hdr), .q_o(done_hdr_o));

  assign arr_idle = s_q == S_IDLE && inflight_empty && !drain_q;
  assign idle_o   = arr_idle && p_q == P_IDLE;

`ifndef SYNTHESIS
  // The PE tile is timed with a two cycle path from its configuration
  // registers. Control must trail a change by two cycles here; the skew stage
  // of the array adds a third one before a PE uses it.
  logic [1:0][3:0] cfg_hist;
  always_ff @(posedge clk_i) begin
    cfg_hist <= {cfg_hist[0], {ws_q, prec_q, uns_q}};
    if (rst_ni && (a_valid_o || w_load_o || drain_start_o || res_valid_i))
      assert (cfg_hist == {2{ws_q, prec_q, uns_q}}) else $error("configuration changed too late");
  end
  // The reset tree of the array is timed with two cycles as well.
  logic [1:0] rst_hist;
  always_ff @(posedge clk_i) begin
    rst_hist <= {rst_hist[0], rst_ni};
    if (rst_ni && (a_valid_o || w_load_o || drain_start_o))
      assert (&rst_hist) else $error("array used too early after reset");
  end
  always_ff @(posedge clk_i)
    if (rst_ni) begin
      assert (!(res_valid_i && (inflight_empty || t.nop))) else $error("result without tile");
      assert (!(p_q == P_LOAD && s_q == S_STREAM && !s_ws)) else $error("WBUF read conflict");
    end
`endif
endmodule
