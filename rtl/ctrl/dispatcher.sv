// SPDX-License-Identifier: Apache-2.0
// Instruction queue, per-unit queues and dependency tokens.
//
// The units run asynchronously; order between them is only enforced through
// four token counters, as in decoupled access/execute machines:
//
//      LOAD  --(load2exec)-->  EXEC  --(exec2store)-->  STORE
//      LOAD  <--(exec2load)--  EXEC  <--(store2exec)--  STORE
module dispatcher
  import pengine_pkg::*;
#(
    parameter int unsigned IQ_DEPTH = 16,
    parameter int unsigned UQ_DEPTH = 4
) (
    input  logic               clk_i,
    input  logic               rst_ni,
    input  logic               push_i,
    input  logic [INSTR_W-1:0] instr_i,
    output logic [7:0]         free_o,
    output logic               bad_op_o,

    output logic [2:0]              u_valid_o,  // indexed by unit_e
    input  logic [2:0]              u_ready_i,
    output logic [2:0][INSTR_W-1:0] u_instr_o,

    input  logic       [2:0] done_i,
    input  instr_hdr_t [2:0] done_hdr_i,
    output logic             irq_o,
    output logic             busy_o,
    output logic [31:0]      retired_o
);
  localparam int unsigned CW = $clog2(IQ_DEPTH);
  logic iq_empty, iq_pop;
  logic [INSTR_W-1:0] iq;
  logic [CW:0] iq_cnt;
  sync_fifo #(.W(INSTR_W), .DEPTH(IQ_DEPTH)) u_iq (
      .clk_i, .rst_ni, .push_i, .data_i(instr_i), .full_o(),
      .pop_i(iq_pop), .data_o(iq), .empty_o(iq_empty), .count_o(iq_cnt));
  assign free_o = 8'(IQ_DEPTH) - 8'(iq_cnt);

  // ------------------------------------------------------------------ decode
  logic [1:0] unit;
  logic bad;
  logic [2:0] uq_full, uq_empty;
  always_comb begin
    bad = 1'b0;
    unique case (iq[2:0])
      OP_NOP: begin
        unit = iq[9:8];
        bad  = iq[9:8] == 2'd3;
      end
      OP_LOAD:              unit = UNIT_LOAD;
      OP_EXEC:              unit = UNIT_EXEC;
      OP_REQUANT, OP_STORE: unit = UNIT_STORE;
      default: begin
        unit = 2'd3;
        bad  = 1'b1;
      end
    endcase
  end
  assign iq_pop   = !iq_empty && (bad || !uq_full[unit]);
  assign bad_op_o = iq_pop && bad;

  // ----------------------------------------------------------- unit queues
  // token counter indices
  localparam int unsigned L2E = 0, E2L = 1, E2S = 2, S2E = 3;
  logic [3:0][7:0] tok;
  logic [3:0] tok_inc, tok_dec;
  logic [2:0] dep_ok, fire;
  instr_hdr_t [2:0] h;

  for (genvar u = 0; u < 3; u++) begin : g_uq
    sync_fifo #(.W(INSTR_W), .DEPTH(UQ_DEPTH)) u_q (
        .clk_i, .rst_ni, .push_i(iq_pop && !bad && unit == 2'(u)), .data_i(iq),
        .full_o(uq_full[u]), .pop_i(fire[u]), .data_o(u_instr_o[u]),
        .empty_o(uq_empty[u]), .count_o());
    assign h[u]         = u_instr_o[u][7:0];
    assign u_valid_o[u] = !uq_empty[u] && dep_ok[u];
    assign fire[u]      = u_valid_o[u] && u_ready_i[u];
  end

  assign dep_ok[UNIT_LOAD]  = !h[UNIT_LOAD].pop_next || tok[E2L] != '0;
  assign dep_ok[UNIT_EXEC]  = (!h[UNIT_EXEC].pop_prev || tok[L2E] != '0) &&
                              (!h[UNIT_EXEC].pop_next || tok[S2E] != '0);
  assign dep_ok[UNIT_STORE] = !h[UNIT_STORE].pop_prev || tok[E2S] != '0;

  assign tok_dec[E2L] = fire[UNIT_LOAD] && h[UNIT_LOAD].pop_next;
  assign tok_dec[L2E] = fire[UNIT_EXEC] && h[UNIT_EXEC].pop_prev;
  assign tok_dec[S2E] = fire[UNIT_EXEC] && h[UNIT_EXEC].pop_next;
  assign tok_dec[E2S] = fire[UNIT_STORE] && h[UNIT_STORE].pop_prev;
  assign tok_inc[L2E] = done_i[UNIT_LOAD] && done_hdr_i[UNIT_LOAD].push_next;
  assign tok_inc[E2L] = done_i[UNIT_EXEC] && done_hdr_i[UNIT_EXEC].push_prev;
  assign tok_inc[E2S] = done_i[UNIT_EXEC] && done_hdr_i[UNIT_EXEC].push_next;
  assign tok_inc[S2E] = done_i[UNIT_STORE] && done_hdr_i[UNIT_STORE].push_prev;

  // -------------------------------------------------------------- bookkeeping
  logic [31:0] open_q;  // accepted but not retired
  logic [1:0] n_done;
  assign n_done = 2'(done_i[0]) + 2'(done_i[1]) + 2'(done_i[2]);
  assign busy_o = open_q != '0;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      tok       <= '0;
      open_q    <= '0;
      retired_o <= '0;
      irq_o     <= 1'b0;
    end else begin
      for (int i = 0; i < 4; i++) tok[i] <= tok[i] + 8'(tok_inc[i]) - 8'(tok_dec[i]);
      open_q    <= open_q + 32'(push_i) - 32'(n_done) - 32'(bad_op_o);
      retired_o <= retired_o + 32'(n_done);
      irq_o     <= |{done_i[0] & done_hdr_i[0].irq, done_i[1] & done_hdr_i[1].irq,
                     done_i[2] & done_hdr_i[2].irq};
    end
endmodule
