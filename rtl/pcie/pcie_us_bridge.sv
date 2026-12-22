// SPDX-License-Identifier: Apache-2.0
// Bridge between the UltraScale+ PCIe transaction interface and AXI.
//
//   CQ/CC : host MMIO -> AXI4-Lite master (CSR access)
//   RQ/RC : AXI4 slave -> memory read / write TLPs (DMA)
//   irq   : rising edge -> MSI vector 0
module pcie_us_bridge (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic irq_i,

    input  logic [511:0] s_axis_cq_tdata,
    input  logic [15:0]  s_axis_cq_tkeep,
    input  logic [182:0] s_axis_cq_tuser,
    input  logic         s_axis_cq_tlast,
    input  logic         s_axis_cq_tvalid,
    output logic         s_axis_cq_tready,
    output logic [511:0] m_axis_cc_tdata,
    output logic [15:0]  m_axis_cc_tkeep,
    output logic [80:0]  m_axis_cc_tuser,
    output logic         m_axis_cc_tlast,
    output logic         m_axis_cc_tvalid,
    input  logic         m_axis_cc_tready,
    output logic [511:0] m_axis_rq_tdata,
    output logic [15:0]  m_axis_rq_tkeep,
    output logic [136:0] m_axis_rq_tuser,
    output logic         m_axis_rq_tlast,
    output logic         m_axis_rq_tvalid,
    input  logic         m_axis_rq_tready,
    input  logic [511:0] s_axis_rc_tdata,
    input  logic [15:0]  s_axis_rc_tkeep,
    input  logic [160:0] s_axis_rc_tuser,
    input  logic         s_axis_rc_tlast,
    input  logic         s_axis_rc_tvalid,
    output logic         s_axis_rc_tready,
    input  logic [1:0]   cfg_max_payload,
    input  logic [2:0]   cfg_max_read_req,
    input  logic [3:0]   cfg_interrupt_msi_enable,
    output logic [31:0]  cfg_interrupt_msi_int,
    input  logic         cfg_interrupt_msi_sent,
    input  logic         cfg_interrupt_msi_fail,

    output logic [11:0] m_axil_awaddr,
    output logic        m_axil_awvalid,
    input  logic        m_axil_awready,
    output logic [31:0] m_axil_wdata,
    output logic [3:0]  m_axil_wstrb,
    output logic        m_axil_wvalid,
    input  logic        m_axil_wready,
    input  logic [1:0]  m_axil_bresp,
    input  logic        m_axil_bvalid,
    output logic        m_axil_bready,
    output logic [11:0] m_axil_araddr,
    output logic        m_axil_arvalid,
    input  logic        m_axil_arready,
    input  logic [31:0] m_axil_rdata,
    input  logic [1:0]  m_axil_rresp,
    input  logic        m_axil_rvalid,
    output logic        m_axil_rready,

    input  logic [3:0]   s_axi_awid,
    input  logic [63:0]  s_axi_awaddr,
    input  logic [7:0]   s_axi_awlen,
    input  logic         s_axi_awvalid,
    output logic         s_axi_awready,
    input  logic [511:0] s_axi_wdata,
    input  logic [63:0]  s_axi_wstrb,
    input  logic         s_axi_wlast,
    input  logic         s_axi_wvalid,
    output logic         s_axi_wready,
    output logic [3:0]   s_axi_bid,
    output logic [1:0]   s_axi_bresp,
    output logic         s_axi_bvalid,
    input  logic         s_axi_bready,
    input  logic [3:0]   s_axi_arid,
    input  logic [63:0]  s_axi_araddr,
    input  logic [7:0]   s_axi_arlen,
    input  logic         s_axi_arvalid,
    output logic         s_axi_arready,
    output logic [3:0]   s_axi_rid,
    output logic [511:0] s_axi_rdata,
    output logic [1:0]   s_axi_rresp,
    output logic         s_axi_rlast,
    output logic         s_axi_rvalid,
    input  logic         s_axi_rready
);
  pcie_cq_axil u_cq (
      .clk_i, .rst_ni,
      .s_axis_cq_tdata, .s_axis_cq_tuser, .s_axis_cq_tlast, .s_axis_cq_tvalid, .s_axis_cq_tready,
      .m_axis_cc_tdata, .m_axis_cc_tkeep, .m_axis_cc_tlast, .m_axis_cc_tvalid, .m_axis_cc_tready,
      .m_axil_awaddr, .m_axil_awvalid, .m_axil_awready, .m_axil_wdata, .m_axil_wstrb,
      .m_axil_wvalid, .m_axil_wready, .m_axil_bvalid, .m_axil_bready,
      .m_axil_araddr, .m_axil_arvalid, .m_axil_arready, .m_axil_rdata, .m_axil_rvalid,
      .m_axil_rready);
  assign m_axis_cc_tuser = '0;

  logic rd_valid, rd_ready;
  logic [127:0] rd_desc;
  pcie_rd_dma u_rd (
      .clk_i, .rst_ni, .cfg_max_read_req,
      .s_axi_araddr, .s_axi_arlen, .s_axi_arvalid, .s_axi_arready,
      .s_axi_rdata, .s_axi_rresp, .s_axi_rlast, .s_axi_rvalid, .s_axi_rready,
      .req_valid_o(rd_valid), .req_ready_i(rd_ready), .req_desc_o(rd_desc),
      .s_axis_rc_tdata, .s_axis_rc_tlast, .s_axis_rc_tvalid, .s_axis_rc_tready);

  // write TLPs own the request interface from their first to their last beat
  pcie_wr_dma u_wr (
      .clk_i, .rst_ni, .cfg_max_payload,
      .s_axi_awaddr, .s_axi_awlen, .s_axi_awvalid, .s_axi_awready,
      .s_axi_wdata, .s_axi_wvalid, .s_axi_wready,
      .s_axi_bresp, .s_axi_bvalid, .s_axi_bready,
      .rd_valid_i(rd_valid), .rd_ready_o(rd_ready), .rd_desc_i(rd_desc),
      .m_axis_rq_tdata, .m_axis_rq_tkeep, .m_axis_rq_tlast, .m_axis_rq_tvalid, .m_axis_rq_tready);
  // first_be[3:0], last_be[11:8]: transfers always cover whole beats
  assign m_axis_rq_tuser = 137'h0F0F;
  assign s_axi_bid = '0;
  assign s_axi_rid = '0;

  // --------------------------------------------------------------------- MSI
  logic irq_q, msi_wait;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      irq_q                 <= 1'b0;
      msi_wait              <= 1'b0;
      cfg_interrupt_msi_int <= '0;
    end else begin
      cfg_interrupt_msi_int <= '0;
      if (cfg_interrupt_msi_sent || cfg_interrupt_msi_fail) msi_wait <= 1'b0;
      if (!irq_i) irq_q <= 1'b0;
      else if (!irq_q && !msi_wait && cfg_interrupt_msi_enable[0]) begin
        irq_q                 <= 1'b1;
        msi_wait              <= 1'b1;
        cfg_interrupt_msi_int <= 32'd1;
      end
    end

  logic unused;
  assign unused = ^{s_axis_cq_tkeep, s_axis_rc_tkeep, s_axis_rc_tuser, m_axil_bresp, m_axil_rresp,
                    cfg_interrupt_msi_enable, s_axi_awid, s_axi_arid, s_axi_wstrb, s_axi_wlast};
endmodule
