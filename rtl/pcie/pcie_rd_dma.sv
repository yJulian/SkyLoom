// SPDX-License-Identifier: Apache-2.0
// Requester side, receive: AXI read bursts -> memory read TLPs, completions
// -> AXI read data.
//
// Every request owns a tag and a slot in the reorder buffer. Completions of
// different tags may arrive interleaved and out of order; the ring of tags
// restores the order. Requests are 64 byte aligned, therefore every completion
// carries whole beats (the read completion boundary is at least 64 bytes).
module pcie_rd_dma #(
    parameter int unsigned TAGS  = 32,
    parameter int unsigned BEATS = 8     // 512 byte per request at most
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic [2:0] cfg_max_read_req,

    input  logic [63:0]  s_axi_araddr,
    input  logic [7:0]   s_axi_arlen,
    input  logic         s_axi_arvalid,
    output logic         s_axi_arready,
    output logic [511:0] s_axi_rdata,
    output logic [1:0]   s_axi_rresp,
    output logic         s_axi_rlast,
    output logic         s_axi_rvalid,
    input  logic         s_axi_rready,

    output logic         req_valid_o,
    input  logic         req_ready_i,
    output logic [127:0] req_desc_o,

    input  logic [511:0] s_axis_rc_tdata,
    input  logic         s_axis_rc_tlast,
    input  logic         s_axis_rc_tvalid,
    output logic         s_axis_rc_tready
);
  localparam int unsigned TW = $clog2(TAGS);
  localparam int unsigned BW = $clog2(BEATS);

  // ---------------------------------------------------------------- requests
  logic [63:0] addr_q;
  logic [8:0] rem_q, mrrs;
  logic [BW:0] n;
  logic [TW:0] head_q, tail_q;  // tail: next tag to issue, head: next to return
  logic full, req_hs;
  assign mrrs = cfg_max_read_req >= 3'd2 ? 9'(BEATS) : 9'd2 << cfg_max_read_req;
  assign n    = rem_q > mrrs ? (BW+1)'(mrrs) : (BW+1)'(rem_q);
  assign full = (tail_q - head_q) == (TW+1)'(TAGS);

  assign s_axi_arready = rem_q == '0;
  assign req_valid_o   = rem_q != '0 && !full;
  assign req_hs        = req_valid_o && req_ready_i;
  assign req_desc_o    = {24'b0, 8'(tail_q[TW-1:0]), 16'b0, 1'b0, 4'b0000,
                          11'({n, 4'b0000}), addr_q[63:2], 2'b00};

  logic [TAGS-1:0][BW:0] want, got;
  logic [TAGS-1:0] is_last, bad;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      rem_q  <= '0;
      tail_q <= '0;
    end else begin
      if (s_axi_arvalid && s_axi_arready) rem_q <= 9'(s_axi_arlen) + 1'b1;
      if (req_hs) begin
        rem_q  <= rem_q - 9'(n);
        tail_q <= tail_q + 1'b1;
      end
    end
  always_ff @(posedge clk_i)
    if (s_axi_arvalid && s_axi_arready) addr_q <= s_axi_araddr;
    else if (req_hs) addr_q <= addr_q + (64'(n) << 6);

  // ------------------------------------------------------------- completions
  logic sop_q, wr_en, rc_err;
  logic [415:0] carry_q;
  logic [TW-1:0] tag_q;
  assign s_axis_rc_tready = 1'b1;  // space is reserved when the request is sent
  assign wr_en  = s_axis_rc_tvalid && !sop_q;
  assign rc_err = s_axis_rc_tdata[45:43] != 3'b000 || s_axis_rc_tdata[15:12] != 4'b0000;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      sop_q   <= 1'b1;
      got     <= '0;
      want    <= '0;
      is_last <= '0;
      bad     <= '0;
    end else begin
      if (req_hs) begin
        got[tail_q[TW-1:0]]     <= '0;
        want[tail_q[TW-1:0]]    <= n;
        is_last[tail_q[TW-1:0]] <= 9'(n) == rem_q;
        bad[tail_q[TW-1:0]]     <= 1'b0;
      end
      if (s_axis_rc_tvalid) begin
        sop_q <= s_axis_rc_tlast;
        if (sop_q && rc_err) begin  // no data will follow: complete with an error
          bad[s_axis_rc_tdata[64+:TW]] <= 1'b1;
          got[s_axis_rc_tdata[64+:TW]] <= want[s_axis_rc_tdata[64+:TW]];
        end
        if (wr_en) got[tag_q] <= got[tag_q] + 1'b1;
      end
    end
  always_ff @(posedge clk_i)
    if (s_axis_rc_tvalid) begin
      carry_q <= s_axis_rc_tdata[511:96];
      if (sop_q) tag_q <= s_axis_rc_tdata[64+:TW];
    end

  // ------------------------------------------------------------------ return
  logic [BW:0] rcnt;
  logic [TW-1:0] h;
  logic [2:0] credit;
  logic rd_en, rd_end, v1, v2, f_empty;
  logic [2:0] m1, m2;
  logic [511:0] ram_q;
  assign h      = head_q[TW-1:0];
  assign rd_en  = head_q != tail_q && got[h] == want[h] && credit != '0;
  assign rd_end = rcnt == want[h] - 1'b1;

  sram_1r1w #(.WIDTH(512), .DEPTH(TAGS * BEATS)) u_rob (
      .clk_i,
      .we_i(wr_en), .waddr_i({tag_q, got[tag_q][BW-1:0]}),
      .wdata_i({s_axis_rc_tdata[95:0], carry_q}), .wbe_i('1),
      .re_i(rd_en), .raddr_i({h, rcnt[BW-1:0]}), .rdata_o(ram_q));

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      head_q <= '0;
      rcnt   <= '0;
      credit <= 3'd4;
      {v1, v2} <= '0;
    end else begin
      {v1, v2} <= {rd_en, v1};
      credit   <= credit + 3'(s_axi_rvalid && s_axi_rready) - 3'(rd_en);
      if (rd_en) begin
        rcnt <= rd_end ? '0 : rcnt + 1'b1;
        if (rd_end) head_q <= head_q + 1'b1;
      end
    end
  always_ff @(posedge clk_i) begin
    m1 <= {bad[h], 1'b0, rd_end && is_last[h]};
    m2 <= m1;
  end

  sync_fifo #(.W(515), .DEPTH(4)) u_out (
      .clk_i, .rst_ni, .push_i(v2), .data_i({m2, ram_q}), .full_o(),
      .pop_i(s_axi_rready), .data_o({s_axi_rresp, s_axi_rlast, s_axi_rdata}),
      .empty_o(f_empty), .count_o());
  assign s_axi_rvalid = !f_empty;
endmodule
