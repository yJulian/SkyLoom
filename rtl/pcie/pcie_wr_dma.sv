// SPDX-License-Identifier: Apache-2.0
// Requester side, transmit: AXI write bursts -> memory write TLPs. Also merges
// the single beat read requests of pcie_rd_dma into the request stream.
//
// AXI bursts are beat aligned and stay within 4 KiB, so cutting them into
// pieces of the maximum payload size always yields legal TLPs. The 16 byte
// descriptor shifts the payload: n data beats need n + 1 stream beats.
module pcie_wr_dma (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic [1:0] cfg_max_payload,

    input  logic [63:0]  s_axi_awaddr,
    input  logic [7:0]   s_axi_awlen,
    input  logic         s_axi_awvalid,
    output logic         s_axi_awready,
    input  logic [511:0] s_axi_wdata,
    input  logic         s_axi_wvalid,
    output logic         s_axi_wready,
    output logic [1:0]   s_axi_bresp,
    output logic         s_axi_bvalid,
    input  logic         s_axi_bready,

    input  logic         rd_valid_i,
    output logic         rd_ready_o,
    input  logic [127:0] rd_desc_i,

    output logic [511:0] m_axis_rq_tdata,
    output logic [15:0]  m_axis_rq_tkeep,
    output logic         m_axis_rq_tlast,
    output logic         m_axis_rq_tvalid,
    input  logic         m_axis_rq_tready
);
  // registered output stage
  logic out_free, push, o_last;
  logic [511:0] o_data;
  logic [15:0] o_keep;
  assign out_free = !m_axis_rq_tvalid || m_axis_rq_tready;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) m_axis_rq_tvalid <= 1'b0;
    else if (out_free) m_axis_rq_tvalid <= push;
  always_ff @(posedge clk_i)
    if (out_free) {m_axis_rq_tdata, m_axis_rq_tkeep, m_axis_rq_tlast} <= {o_data, o_keep, o_last};

  typedef enum logic [1:0] {HEAD, BODY, TAIL} state_e;
  state_e state_q;
  logic [63:0] addr_q;
  logic [8:0] rem_q;      // beats left in the AXI burst
  logic [4:0] cnt_q;      // beats left in the TLP
  logic [127:0] carry_q;
  logic [8:0] mps;
  logic [4:0] n;
  logic head_rd, head_wr, take_w;

  assign mps = 9'd2 << cfg_max_payload;
  assign n   = rem_q > mps ? 5'(mps) : 5'(rem_q);

  assign s_axi_awready = rem_q == '0 && !s_axi_bvalid;
  assign s_axi_bresp   = 2'b00;

  assign head_rd    = state_q == HEAD && rd_valid_i;  // reads first: they are short
  assign head_wr    = state_q == HEAD && !rd_valid_i && rem_q != '0 && s_axi_wvalid;
  assign rd_ready_o = head_rd && out_free;
  assign take_w     = out_free && (head_wr || (state_q == BODY && s_axi_wvalid));
  assign s_axi_wready = take_w;

  logic [127:0] wr_desc;
  assign wr_desc = {32'b0, 16'b0, 1'b0, 4'b0001, 2'b00, n, 4'b0000, addr_q[63:2], 2'b00};

  always_comb begin
    push   = 1'b0;
    o_last = 1'b0;
    o_keep = '1;
    o_data = {s_axi_wdata[383:0], carry_q};
    unique case (state_q)
      HEAD: begin
        push = head_rd || head_wr;
        if (head_rd) begin
          o_data = 512'(rd_desc_i);
          o_keep = 16'h000F;
          o_last = 1'b1;
        end else o_data = {s_axi_wdata[383:0], wr_desc};
      end
      BODY: push = s_axi_wvalid;
      default: begin
        push   = 1'b1;
        o_data = 512'(carry_q);
        o_keep = 16'h000F;
        o_last = 1'b1;
      end
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      state_q      <= HEAD;
      rem_q        <= '0;
      cnt_q        <= '0;
      s_axi_bvalid <= 1'b0;
    end else begin
      if (s_axi_bready) s_axi_bvalid <= 1'b0;
      if (s_axi_awvalid && s_axi_awready) rem_q <= 9'(s_axi_awlen) + 1'b1;
      if (take_w) begin
        rem_q <= rem_q - 1'b1;
        cnt_q <= state_q == HEAD ? n - 1'b1 : cnt_q - 1'b1;
        state_q <= (state_q == HEAD ? n : cnt_q) == 5'd1 ? TAIL : BODY;
      end
      if (state_q == TAIL && out_free) begin
        state_q <= HEAD;
        // memory writes are posted: done once handed to the core
        if (rem_q == '0) s_axi_bvalid <= 1'b1;
      end
    end

  always_ff @(posedge clk_i) begin
    if (s_axi_awvalid && s_axi_awready) addr_q <= s_axi_awaddr;
    else if (take_w) addr_q <= addr_q + 64'd64;
    if (take_w) carry_q <= s_axi_wdata[511:384];
  end
endmodule
