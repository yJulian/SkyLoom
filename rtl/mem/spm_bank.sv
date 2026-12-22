// SPDX-License-Identifier: Apache-2.0
// Scratchpad bank that is accessed at two granularities:
//   word : WORD_W bits, native width of the array edge
//   beat : BEAT_W bits, native width of the external bus
// Storage is one line of max(WORD_W, BEAT_W) bits, split into chunks of the
// smaller width, so both access types reach full bandwidth and only the
// addressed chunks are activated. Widths must be powers of two.
module spm_bank #(
    parameter int unsigned WORD_W = 256,
    parameter int unsigned BEAT_W = 512,
    parameter int unsigned WORDS  = 1024,
    localparam int unsigned LINE_W  = WORD_W > BEAT_W ? WORD_W : BEAT_W,
    localparam int unsigned CHUNK_W = WORD_W > BEAT_W ? BEAT_W : WORD_W,
    localparam int unsigned NCH     = LINE_W / CHUNK_W,
    localparam int unsigned LINES   = WORDS * WORD_W / LINE_W,
    localparam int unsigned CW      = NCH > 1 ? $clog2(NCH) : 1
) (
    input  logic                clk_i,
    // write: exactly one kind per cycle
    input  logic                wr_i,
    input  logic                wr_is_beat_i,
    input  logic [15:0]         wr_addr_i,      // in words or beats
    input  logic [LINE_W-1:0]   wr_data_i,      // right aligned
    input  logic [LINE_W/8-1:0] wr_be_i,        // right aligned
    // read, data valid two cycles later
    input  logic                rd_i,
    input  logic                rd_is_beat_i,
    input  logic [15:0]         rd_addr_i,
    output logic [WORD_W-1:0]   rd_word_o,
    output logic [BEAT_W-1:0]   rd_beat_o
);
  localparam bit WORD_SMALL = WORD_W < BEAT_W;
  localparam bit BEAT_SMALL = BEAT_W < WORD_W;
  localparam int unsigned SH = $clog2(NCH);
  localparam int unsigned LAW = LINES > 1 ? $clog2(LINES) : 1;

  logic wr_part, rd_part;
  logic [CW-1:0] wr_ch, rd_ch, rd_ch_q, rd_ch_q2;
  logic [LAW-1:0] wr_line, rd_line;
  assign wr_part = wr_is_beat_i ? BEAT_SMALL : WORD_SMALL;  // accesses one chunk only
  assign rd_part = rd_is_beat_i ? BEAT_SMALL : WORD_SMALL;
  assign wr_ch   = NCH > 1 ? CW'(wr_addr_i) : '0;
  assign rd_ch   = NCH > 1 ? CW'(rd_addr_i) : '0;
  assign wr_line = wr_part ? LAW'(wr_addr_i >> SH) : LAW'(wr_addr_i);
  assign rd_line = rd_part ? LAW'(rd_addr_i >> SH) : LAW'(rd_addr_i);

  always_ff @(posedge clk_i) begin
    rd_ch_q  <= rd_part ? rd_ch : '0;
    rd_ch_q2 <= rd_ch_q;
  end

  logic [NCH-1:0][CHUNK_W-1:0] rline;
  for (genvar i = 0; i < NCH; i++) begin : g_ch
    logic [CHUNK_W-1:0]   wd;
    logic [CHUNK_W/8-1:0] wb;
    assign wd = wr_part ? wr_data_i[CHUNK_W-1:0] : wr_data_i[i*CHUNK_W+:CHUNK_W];
    assign wb = wr_part ? wr_be_i[CHUNK_W/8-1:0] : wr_be_i[i*CHUNK_W/8+:CHUNK_W/8];
    sram_1r1w #(.WIDTH(CHUNK_W), .DEPTH(LINES)) u_sram (
        .clk_i,
        .we_i(wr_i && (!wr_part || wr_ch == CW'(i))), .waddr_i(wr_line),
        .wdata_i(wd), .wbe_i(wb),
        .re_i(rd_i && (!rd_part || rd_ch == CW'(i))), .raddr_i(rd_line),
        .rdata_o(rline[i])
    );
  end

  if (WORD_SMALL) begin : g_rw
    assign rd_word_o = rline[rd_ch_q2];
    assign rd_beat_o = rline;
  end else if (BEAT_SMALL) begin : g_rb
    assign rd_beat_o = rline[rd_ch_q2];
    assign rd_word_o = rline;
  end else begin : g_eq
    assign rd_word_o = rline;
    assign rd_beat_o = rline;
  end

  logic unused;
  assign unused = ^{wr_addr_i, rd_addr_i};
endmodule
