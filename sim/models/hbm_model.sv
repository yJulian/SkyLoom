// SPDX-License-Identifier: Apache-2.0
// Behavioural HBM stack behind one wide AXI4 port. Simulation only.
//
// Beats are interleaved over NPC pseudo channels. Each channel models an open
// row per bank (hit: tCL, miss: tRP + tRCD + tCL), its data bus occupancy and
// periodic refresh. Times are in controller clock cycles. Reads and writes are
// answered in order; storage is sparse.
module hbm_model #(
    parameter int unsigned DATA_W = 512,
    parameter int unsigned NPC    = 8,
    parameter int unsigned NBANK  = 16,
    parameter int unsigned T_CL   = 14,
    parameter int unsigned T_RCD  = 14,
    parameter int unsigned T_RP   = 14,
    parameter int unsigned T_BUS  = 4,     // channel occupancy per beat
    parameter int unsigned T_REFI = 3900,
    parameter int unsigned T_RFC  = 260
) (
    input  logic                clk,
    input  logic                rst_n,
    input  logic [3:0]          s_axi_awid,
    input  logic [63:0]         s_axi_awaddr,
    input  logic [7:0]          s_axi_awlen,
    input  logic [2:0]          s_axi_awsize,   // full width INCR bursts only
    input  logic [1:0]          s_axi_awburst,
    input  logic                s_axi_awvalid,
    output logic                s_axi_awready,
    input  logic [DATA_W-1:0]   s_axi_wdata,
    input  logic [DATA_W/8-1:0] s_axi_wstrb,
    input  logic                s_axi_wlast,
    input  logic                s_axi_wvalid,
    output logic                s_axi_wready,
    output logic [3:0]          s_axi_bid,
    output logic [1:0]          s_axi_bresp,
    output logic                s_axi_bvalid,
    input  logic                s_axi_bready,
    input  logic [3:0]          s_axi_arid,
    input  logic [63:0]         s_axi_araddr,
    input  logic [7:0]          s_axi_arlen,
    input  logic [2:0]          s_axi_arsize,
    input  logic [1:0]          s_axi_arburst,
    input  logic                s_axi_arvalid,
    output logic                s_axi_arready,
    output logic [3:0]          s_axi_rid,
    output logic [DATA_W-1:0]   s_axi_rdata,
    output logic [1:0]          s_axi_rresp,
    output logic                s_axi_rlast,
    output logic                s_axi_rvalid,
    input  logic                s_axi_rready
);
  localparam int BB = $clog2(DATA_W / 8);
  localparam int PB = $clog2(NPC);

  typedef struct {
    longint unsigned beat;
    longint unsigned due;
    logic            last;
    logic [3:0]      id;
  } req_t;

  logic [DATA_W-1:0] mem [longint unsigned];
  longint unsigned now;
  longint unsigned pc_free [NPC];
  longint unsigned open_row [NPC*NBANK];
  req_t rq [$];
  longint unsigned hits, misses;

  // Schedules one beat on its channel and returns the completion time.
  // Address map per channel: 16 beats (1 KiB) per row, then bank, then row.
  function automatic longint unsigned schedule(longint unsigned beat);
    int pc = int'(beat % 64'(NPC));
    longint unsigned local_b = beat >> PB;
    int bank = int'((local_b >> 4) % 64'(NBANK));
    longint unsigned row = ((local_b >> 4) / 64'(NBANK)) + 1;  // 0 = closed
    longint unsigned t = pc_free[pc] > now ? pc_free[pc] : now;
    if (t % 64'(T_REFI) < 64'(T_RFC)) t = t - t % 64'(T_REFI) + 64'(T_RFC);
    if (open_row[pc*NBANK+bank] == row) hits++;
    else begin
      misses++;
      open_row[pc*NBANK+bank] = row;
      t += 64'(T_RP + T_RCD);
    end
    pc_free[pc] = t + 64'(T_BUS);
    return t + 64'(T_CL);
  endfunction

  always @(posedge clk)
    if (rst_n) begin
      assert (!s_axi_awvalid || (s_axi_awsize == 3'(BB) && s_axi_awburst == 2'b01))
      else $error("unsupported write burst");
      assert (!s_axi_arvalid || (s_axi_arsize == 3'(BB) && s_axi_arburst == 2'b01))
      else $error("unsupported read burst");
    end

  // writes
  logic aw_open;
  logic [63:0] wbeat;
  logic [3:0] wid;
  assign s_axi_awready = !aw_open && !s_axi_bvalid;
  assign s_axi_wready  = aw_open;
  assign s_axi_bresp   = 2'b00;
  assign s_axi_rresp   = 2'b00;
  assign s_axi_arready = rq_size < 512;
  int rq_size;

  always @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      now          <= 64'(T_RFC);
      aw_open      <= 1'b0;
      s_axi_bvalid <= 1'b0;
      s_axi_rvalid <= 1'b0;
      s_axi_rlast  <= 1'b0;
      s_axi_rid    <= '0;
      s_axi_bid    <= '0;
      s_axi_rdata  <= '0;
      rq_size      <= 0;
      hits         = 0;
      misses       = 0;
      rq.delete();
      for (int i = 0; i < NPC; i++) pc_free[i] = 0;
      for (int i = 0; i < NPC * NBANK; i++) open_row[i] = 0;
    end else begin
      now <= now + 1;
      if (s_axi_bready) s_axi_bvalid <= 1'b0;
      if (s_axi_awvalid && s_axi_awready) begin
        aw_open <= 1'b1;
        wbeat   <= s_axi_awaddr >> BB;
        wid     <= s_axi_awid;
      end
      if (s_axi_wvalid && s_axi_wready) begin
        logic [DATA_W-1:0] line;
        line = mem.exists(wbeat) ? mem[wbeat] : '0;
        for (int b = 0; b < DATA_W / 8; b++) if (s_axi_wstrb[b]) line[8*b+:8] = s_axi_wdata[8*b+:8];
        mem[wbeat] = line;
        void'(schedule(wbeat));
        wbeat <= wbeat + 1;
        if (s_axi_wlast) begin
          aw_open      <= 1'b0;
          s_axi_bvalid <= 1'b1;
          s_axi_bid    <= wid;
        end
      end
      // reads
      if (s_axi_arvalid && s_axi_arready)
        for (int i = 0; i <= int'(s_axi_arlen); i++) begin
          req_t q;
          q.beat = (s_axi_araddr >> BB) + 64'(i);
          q.due  = schedule(q.beat);
          q.last = i == int'(s_axi_arlen);
          q.id   = s_axi_arid;
          rq.push_back(q);
        end
      if (!s_axi_rvalid || s_axi_rready) begin
        s_axi_rvalid <= 1'b0;
        if (rq.size() != 0 && rq[0].due <= now) begin
          req_t q;
          q = rq.pop_front();
          s_axi_rvalid <= 1'b1;
          s_axi_rdata  <= mem.exists(q.beat) ? mem[q.beat] : '0;
          s_axi_rlast  <= q.last;
          s_axi_rid    <= q.id;
        end
      end
      rq_size <= rq.size();
    end
endmodule
