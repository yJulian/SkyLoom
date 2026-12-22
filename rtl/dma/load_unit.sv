// SPDX-License-Identifier: Apache-2.0
// Load unit: external memory -> scratchpads, one beat per cycle.
//
// Address and data phases are decoupled. Up to four commands may have reads
// outstanding, which hides the latency of PCIe and HBM. Port 0 is the host,
// port 1 the HBM; data returns in command order.
module load_unit
  import pengine_pkg::*;
#(
    parameter int unsigned BEAT_W    = 512,
    parameter int unsigned MAX_BURST = 64
) (
    input  logic       clk_i,
    input  logic       rst_ni,

    input  logic       cmd_valid_i,
    output logic       cmd_ready_o,
    input  instr_mem_t cmd_i,
    output logic       done_o,
    output instr_hdr_t done_hdr_o,
    output logic       idle_o,
    output logic       err_o,

    output logic [1:0]             ar_valid_o,
    input  logic [1:0]             ar_ready_i,
    output logic [63:0]            ar_addr_o,
    output logic [7:0]             ar_len_o,
    input  logic [1:0]             r_valid_i,
    output logic [1:0]             r_ready_o,
    input  logic [1:0][BEAT_W-1:0] r_data_i,
    input  logic [1:0][1:0]        r_resp_i,

    output logic [2:0]        buf_valid_o,  // indexed by buf_e
    input  logic [2:0]        buf_ready_i,
    output logic [15:0]       buf_addr_o,
    output logic [BEAT_W-1:0] buf_data_o,
    output logic [1:0]        beat_o        // performance counter strobes
);
  logic q_full, q_empty, d_pop, ar_busy, ar_valid, ar_mem, take, nop;
  instr_mem_t d;

  assign take        = cmd_valid_i && cmd_ready_o;
  assign cmd_ready_o = !ar_busy && !q_full;
  assign nop         = d.hdr.op != OP_LOAD || d.len == '0;

  burst_split #(.BEAT_BYTES(BEAT_W / 8), .MAX_BURST(MAX_BURST)) u_split (
      .clk_i, .rst_ni,
      .start_i(take && cmd_i.hdr.op == OP_LOAD), .addr_i(cmd_i.ext_addr), .len_i(cmd_i.len),
      .busy_o(ar_busy), .valid_o(ar_valid), .ready_i(ar_ready_i[ar_mem]),
      .addr_o(ar_addr_o), .axlen_o(ar_len_o), .last_o());
  always_ff @(posedge clk_i) if (take) ar_mem <= cmd_i.mem;
  assign ar_valid_o = {ar_valid && ar_mem, ar_valid && !ar_mem};

  sync_fifo #(.W(INSTR_W), .DEPTH(4)) u_desc (
      .clk_i, .rst_ni, .push_i(take), .data_i(cmd_i), .full_o(q_full),
      .pop_i(d_pop), .data_o(d), .empty_o(q_empty), .count_o());

  // -------------------------------------------------------------- data phase
  logic [15:0] cnt;
  logic beat, last, act;
  assign act        = !q_empty && !nop;
  assign last       = cnt == d.len - 16'd1;
  assign beat       = act && r_valid_i[d.mem] && buf_ready_i[d.bufsel];
  assign d_pop      = !q_empty && (nop || (beat && last));
  assign buf_addr_o = d.local_addr + cnt;
  assign buf_data_o = r_data_i[d.mem];
  always_comb begin
    buf_valid_o           = '0;
    r_ready_o             = '0;
    buf_valid_o[d.bufsel] = act && r_valid_i[d.mem];
    r_ready_o[d.mem]      = act && buf_ready_i[d.bufsel];
  end
  assign beat_o = {beat && d.mem, beat && !d.mem};

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      cnt    <= '0;
      done_o <= 1'b0;
      err_o  <= 1'b0;
    end else begin
      if (d_pop) cnt <= '0;
      else if (beat) cnt <= cnt + 1'b1;
      done_o <= d_pop;  // one cycle later the SRAM write has happened
      err_o  <= beat && r_resp_i[d.mem][1];
    end
  always_ff @(posedge clk_i) done_hdr_o <= d.hdr;

  assign idle_o = q_empty && !ar_busy;
endmodule
