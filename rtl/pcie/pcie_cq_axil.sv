// SPDX-License-Identifier: Apache-2.0
// Completer side: memory TLPs from the host become AXI4-Lite accesses.
//
// Requests of up to MAX_DW dwords are supported, so a complete 128 bit
// instruction can be pushed with a single (write combined) TLP. Longer reads
// are answered with Completer Abort, longer writes are dropped.
module pcie_cq_axil (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic [511:0] s_axis_cq_tdata,
    input  logic [182:0] s_axis_cq_tuser,
    input  logic         s_axis_cq_tlast,
    input  logic         s_axis_cq_tvalid,
    output logic         s_axis_cq_tready,
    output logic [511:0] m_axis_cc_tdata,
    output logic [15:0]  m_axis_cc_tkeep,
    output logic         m_axis_cc_tlast,
    output logic         m_axis_cc_tvalid,
    input  logic         m_axis_cc_tready,

    output logic [11:0] m_axil_awaddr,
    output logic        m_axil_awvalid,
    input  logic        m_axil_awready,
    output logic [31:0] m_axil_wdata,
    output logic [3:0]  m_axil_wstrb,
    output logic        m_axil_wvalid,
    input  logic        m_axil_wready,
    input  logic        m_axil_bvalid,
    output logic        m_axil_bready,
    output logic [11:0] m_axil_araddr,
    output logic        m_axil_arvalid,
    input  logic        m_axil_arready,
    input  logic [31:0] m_axil_rdata,
    input  logic        m_axil_rvalid,
    output logic        m_axil_rready
);
  localparam int unsigned MAX_DW = 8;
  typedef enum logic [2:0] {IDLE, SKIP, DEC, WR, WR_B, RD, RD_D, CPL} state_e;
  state_e state_q;

  logic [127:0] desc;
  logic [MAX_DW-1:0][31:0] data_q;
  logic [3:0] fbe, lbe, idx;
  logic [10:0] ndw;
  logic is_rd, is_wr, too_long, last;
  assign ndw      = desc[74:64];
  assign is_rd    = desc[78:75] == 4'd0;
  assign is_wr    = desc[78:75] == 4'd1;
  assign too_long = ndw > 11'(MAX_DW);
  assign last     = 11'(idx) == ndw - 11'd1;

  assign s_axis_cq_tready = state_q == IDLE || state_q == SKIP;

  logic aw_done, w_done;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      state_q <= IDLE;
      idx     <= '0;
      aw_done <= 1'b0;
      w_done  <= 1'b0;
    end else
      unique case (state_q)
        IDLE: begin
          idx <= '0;
          if (s_axis_cq_tvalid) state_q <= s_axis_cq_tlast ? DEC : SKIP;
        end
        SKIP: if (s_axis_cq_tvalid && s_axis_cq_tlast) state_q <= DEC;
        DEC:
          if (is_wr) state_q <= too_long ? IDLE : WR;
          else state_q <= is_rd && !too_long ? RD : CPL;
        WR: begin
          if (m_axil_awready) aw_done <= 1'b1;
          if (m_axil_wready) w_done <= 1'b1;
          if ((aw_done || m_axil_awready) && (w_done || m_axil_wready)) begin
            aw_done <= 1'b0;
            w_done  <= 1'b0;
            state_q <= WR_B;
          end
        end
        WR_B: if (m_axil_bvalid) begin
          idx     <= idx + 1'b1;
          state_q <= last ? IDLE : WR;
        end
        RD: if (m_axil_arready) state_q <= RD_D;
        RD_D: if (m_axil_rvalid) begin
          idx     <= idx + 1'b1;
          state_q <= last ? CPL : RD;
        end
        CPL: if (m_axis_cc_tready) state_q <= IDLE;
      endcase

  always_ff @(posedge clk_i) begin
    if (state_q == IDLE && s_axis_cq_tvalid) begin
      desc   <= s_axis_cq_tdata[127:0];
      data_q <= s_axis_cq_tdata[128+:32*MAX_DW];
      fbe    <= s_axis_cq_tuser[3:0];
      lbe    <= s_axis_cq_tuser[11:8];
    end
    if (state_q == RD_D && m_axil_rvalid) data_q[idx[2:0]] <= m_axil_rdata;
  end

  logic [11:0] addr;
  assign addr           = {desc[11:2], 2'b00} + {6'b0, idx, 2'b00};
  assign m_axil_awaddr  = addr;
  assign m_axil_awvalid = state_q == WR && !aw_done;
  assign m_axil_wdata   = data_q[idx[2:0]];
  assign m_axil_wstrb   = idx == '0 ? fbe : last ? lbe : 4'hF;
  assign m_axil_wvalid  = state_q == WR && !w_done;
  assign m_axil_bready  = state_q == WR_B;
  assign m_axil_araddr  = addr;
  assign m_axil_arvalid = state_q == RD;
  assign m_axil_rready  = state_q == RD_D;

  // -------------------------------------------------------------- completion
  // byte count and lower address follow from the byte enables
  logic [1:0] lead, trail;
  logic [3:0] end_be;
  logic [12:0] nbytes;
  logic ok;
  assign ok     = is_rd && !too_long;
  assign end_be = ndw == 11'd1 ? fbe : lbe;
  always_comb begin
    lead  = fbe[0] ? 2'd0 : fbe[1] ? 2'd1 : fbe[2] ? 2'd2 : fbe[3] ? 2'd3 : 2'd0;
    trail = end_be[3] ? 2'd0 : end_be[2] ? 2'd1 : end_be[1] ? 2'd2 : 2'd3;
    nbytes = {ndw, 2'b00} - 13'(lead) - 13'(trail);
    if (!ok) nbytes = 13'd4;
  end

  logic [95:0] cc;
  always_comb begin
    cc         = '0;
    cc[6:0]    = {desc[6:2], lead};
    cc[28:16]  = nbytes;
    cc[42:32]  = ok ? ndw : '0;
    cc[45:43]  = ok ? 3'b000 : is_rd ? 3'b100 : 3'b001;  // SC, CA, UR
    cc[63:48]  = desc[95:80];     // requester id
    cc[71:64]  = desc[103:96];    // tag
    cc[79:72]  = desc[111:104];   // completer function
    cc[91:89]  = desc[123:121];   // TC
    cc[94:92]  = desc[126:124];   // attributes
  end
  assign m_axis_cc_tdata  = {{(416 - 32 * MAX_DW){1'b0}}, data_q, cc};
  assign m_axis_cc_tkeep  = ok ? ~(16'hFFFF << (4'(ndw) + 4'd3)) : 16'h0007;
  assign m_axis_cc_tlast  = 1'b1;
  assign m_axis_cc_tvalid = state_q == CPL;

  logic unused;
  assign unused = ^{desc, s_axis_cq_tuser, s_axis_cq_tdata[511:384]};
endmodule
