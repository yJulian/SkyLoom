// SPDX-License-Identifier: Apache-2.0
// AXI4-Lite register file: identification, instruction push, irq, counters.
module csr_axil
  import pengine_pkg::*;
#(
    parameter logic [31:0] CONFIG0 = '0,
    parameter logic [31:0] CONFIG1 = '0
) (
    input  logic clk_i,
    input  logic rst_ni,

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

    output logic               push_o,
    output logic [INSTR_W-1:0] instr_o,
    input  logic [7:0]         free_i,
    input  logic               busy_i,
    input  logic [31:0]        retired_i,
    input  logic               irq_i,
    input  logic               bad_op_i,
    input  logic               bus_err_i,
    input  logic [N_PERF-1:0]  perf_i,
    output logic               irq_o
);
  logic wr_en, rd_en, in_page;
  logic [7:0] wa, ra;
  logic [3:0][31:0] ins_q;
  logic irq_st, irq_en, e_ovf, e_bus, e_op, perf_clr;
  logic [N_PERF-1:0][31:0] perf_q;

  // address and data are consumed together
  assign wr_en     = s_awvalid && s_wvalid && !s_bvalid;
  assign s_awready = wr_en;
  assign s_wready  = wr_en;
  assign s_bresp   = 2'b00;
  assign rd_en     = s_arvalid && !s_rvalid;
  assign s_arready = rd_en;
  assign s_rresp   = 2'b00;
  assign wa        = {s_awaddr[7:2], 2'b00};
  assign ra        = {s_araddr[7:2], 2'b00};
  assign in_page   = s_awaddr[11:8] == '0;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      s_bvalid <= 1'b0;
      s_rvalid <= 1'b0;
      ins_q    <= '0;
      irq_st   <= 1'b0;
      irq_en   <= 1'b0;
      push_o   <= 1'b0;
      perf_clr <= 1'b0;
      {e_ovf, e_bus, e_op} <= '0;
    end else begin
      push_o   <= 1'b0;
      perf_clr <= 1'b0;
      if (s_bready) s_bvalid <= 1'b0;
      if (wr_en) begin
        s_bvalid <= 1'b1;
        if (in_page) begin
          unique case (wa)
            CSR_CTRL: perf_clr <= s_wdata[0];
            CSR_STATUS: begin  // write one to clear the sticky errors
              if (s_wdata[1]) e_ovf <= 1'b0;
              if (s_wdata[2]) e_bus <= 1'b0;
              if (s_wdata[3]) e_op <= 1'b0;
            end
            CSR_IRQ_STATUS: if (s_wdata[0]) irq_st <= 1'b0;
            CSR_IRQ_EN: irq_en <= s_wdata[0];
            default:
            if (wa[7:4] == CSR_INSTR0[7:4]) begin
              for (int b = 0; b < 4; b++)
                if (s_wstrb[b]) ins_q[wa[3:2]][8*b+:8] <= s_wdata[8*b+:8];
              if (wa == CSR_INSTR3) begin
                // the push register is not visible in free_i yet
                if (free_i > 8'(push_o)) push_o <= 1'b1;
                else e_ovf <= 1'b1;
              end
            end
          endcase
        end
      end
      if (irq_i) irq_st <= 1'b1;
      if (bus_err_i) e_bus <= 1'b1;
      if (bad_op_i) e_op <= 1'b1;

      if (rd_en) s_rvalid <= 1'b1;
      else if (s_rready) s_rvalid <= 1'b0;
    end
  assign instr_o = ins_q;
  assign irq_o   = irq_st && irq_en;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) perf_q <= '0;
    else
      for (int i = 0; i < N_PERF; i++)
        if (perf_clr) perf_q[i] <= '0;
        else if (perf_i[i]) perf_q[i] <= perf_q[i] + 1'b1;

  always_ff @(posedge clk_i)
    if (rd_en) begin
      s_rdata <= '0;
      if (s_araddr[11:8] == '0)
        unique case (ra)
          CSR_ID:         s_rdata <= PENGINE_ID;
          CSR_VERSION:    s_rdata <= PENGINE_VERSION;
          CSR_CONFIG0:    s_rdata <= CONFIG0;
          CSR_CONFIG1:    s_rdata <= CONFIG1;
          CSR_STATUS:     s_rdata <= 32'({e_op, e_bus, e_ovf, busy_i || push_o});
          CSR_IRQ_STATUS: s_rdata <= 32'(irq_st);
          CSR_IRQ_EN:     s_rdata <= 32'(irq_en);
          CSR_QFREE:      s_rdata <= 32'(free_i) - 32'(push_o);
          CSR_RETIRED:    s_rdata <= retired_i;
          default: begin
            if (ra[7:4] == CSR_INSTR0[7:4]) s_rdata <= ins_q[ra[3:2]];
            if (ra[7:5] == CSR_PERF0[7:5]) s_rdata <= perf_q[ra[4:2]];
          end
        endcase
    end

  logic unused;
  assign unused = ^{s_awaddr[1:0], s_araddr[1:0]};
endmodule
