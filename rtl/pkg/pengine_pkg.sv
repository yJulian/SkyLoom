// SPDX-License-Identifier: Apache-2.0
// PEngine - shared types: precisions, instruction formats, CSR map.
package pengine_pkg;

  // ---------------------------------------------------------------- datapath
  localparam int unsigned CONT_W = 8;   // operand container per PE edge [bit]
  localparam int unsigned PSUM_W = 24;  // partial sum inside the array
  localparam int unsigned ACC_W  = 32;  // accumulator SRAM lane

  // Each PE computes a small dot product between two 8 bit containers.
  typedef enum logic [1:0] {
    PREC_A8W4 = 2'd0,  // 1 MAC : 8b activation x 4b weight
    PREC_A4W4 = 2'd1,  // 2 MACs: 4b x 4b
    PREC_A2W2 = 2'd2,  // 4 MACs: 2b x 2b
    PREC_A1W1 = 2'd3   // 8 MACs: binary, bit 1 = +1, bit 0 = -1
  } prec_e;

  // --------------------------------------------------------------------- ISA
  typedef enum logic [2:0] {
    OP_NOP     = 3'd0,  // token handling only; unit chosen by bits [9:8]
    OP_LOAD    = 3'd1,  // external memory -> ABUF / WBUF / ACC
    OP_EXEC    = 3'd2,  // matrix multiply on the array
    OP_REQUANT = 3'd3,  // ACC -> scale/round/clamp/pack -> ABUF
    OP_STORE   = 3'd4   // ABUF / ACC -> external memory
  } opcode_e;

  typedef enum logic [1:0] {
    UNIT_LOAD  = 2'd0,
    UNIT_EXEC  = 2'd1,
    UNIT_STORE = 2'd2
  } unit_e;

  typedef enum logic [1:0] {
    BUF_ABUF = 2'd0,
    BUF_WBUF = 2'd1,
    BUF_ACC  = 2'd2
  } buf_e;

  localparam int unsigned INSTR_W = 128;

  // bits [7:0], identical in every instruction
  typedef struct packed {
    logic       irq;        // [7] raise interrupt on completion
    logic       push_next;  // [6]
    logic       push_prev;  // [5]
    logic       pop_next;   // [4]
    logic       pop_prev;   // [3]
    logic [2:0] op;         // [2:0]
  } instr_hdr_t;

  typedef struct packed {
    logic [63:0] ext_addr;    // [127:64] byte address, beat aligned
    logic [15:0] rsvd1;       // [63:48]
    logic [15:0] len;         // [47:32] beats
    logic [15:0] local_addr;  // [31:16] buffer address in beats
    logic [4:0]  rsvd0;       // [15:11]
    logic        mem;         // [10] 0 = host, 1 = HBM
    logic [1:0]  bufsel;      // [9:8]
    instr_hdr_t  hdr;
  } instr_mem_t;

  typedef struct packed {
    logic [15:0] rsvd1;       // [127:112]
    logic [15:0] bias_addr;   // [111:96] row address of the bias vector
    logic [15:0] nrows;       // [95:80] OS: result rows to keep
    logic [15:0] len;         // [79:64] OS: K groups, WS: M rows
    logic [15:0] acc_addr;    // [63:48] row address
    logic [15:0] wbuf_addr;   // [47:32] word address
    logic [15:0] abuf_addr;   // [31:16] word address
    logic        bias;        // [15] acc = bias row + result
    logic        acc_shl4;    // [14] acc = (acc << 4) + result
    logic        keep_w;      // [13] WS: reuse the weights in the array
    logic        accumulate;  // [12] acc = acc + result
    logic        a_unsigned;  // [11]
    logic [1:0]  prec;        // [10:9]
    logic        ws;          // [8] 0 = OS, 1 = WS
    instr_hdr_t  hdr;
  } instr_exec_t;

  typedef struct packed {
    logic [40:0] rsvd1;       // [127:87]
    logic        rsvd2;       // [86]
    logic [5:0]  shift;       // [85:80]
    logic [15:0] mult;        // [79:64] unsigned
    logic [15:0] nrows;       // [63:48]
    logic [15:0] abuf_addr;   // [47:32] word address
    logic [15:0] acc_addr;    // [31:16] row address
    logic [3:0]  slot;        // [15:12] sub-word position in the ABUF word
    logic        out_unsigned;// [11] clamp to [0, 2^b-1], i.e. ReLU
    logic        rsvd0;       // [10]
    logic [1:0]  prec;        // [9:8] activation width of the output
    instr_hdr_t  hdr;
  } instr_rq_t;

  // --------------------------------------------------------------------- CSR
  localparam logic [31:0] PENGINE_ID      = 32'h5045_4E47;  // "PENG"
  localparam logic [31:0] PENGINE_VERSION = 32'h0001_0000;

  localparam logic [7:0] CSR_ID         = 8'h00;
  localparam logic [7:0] CSR_VERSION    = 8'h04;
  localparam logic [7:0] CSR_CONFIG0    = 8'h08;  // {cols, rows}
  localparam logic [7:0] CSR_CONFIG1    = 8'h0C;  // log2 {beat bytes, acc, wbuf, abuf}
  localparam logic [7:0] CSR_CTRL       = 8'h10;  // [0] clear counters (self clearing)
  localparam logic [7:0] CSR_STATUS     = 8'h14;  // [0] busy [1] q overflow [2] bus error [3] bad opcode
  localparam logic [7:0] CSR_IRQ_STATUS = 8'h18;  // [0] W1C
  localparam logic [7:0] CSR_IRQ_EN     = 8'h1C;
  localparam logic [7:0] CSR_INSTR0     = 8'h20;  // ..0x2C, writing 0x2C pushes
  localparam logic [7:0] CSR_INSTR3     = 8'h2C;
  localparam logic [7:0] CSR_QFREE      = 8'h30;
  localparam logic [7:0] CSR_RETIRED    = 8'h34;
  localparam logic [7:0] CSR_PERF0      = 8'h40;  // 8 counters, see perf_e

  localparam int unsigned N_PERF = 8;
  typedef enum logic [2:0] {
    PERF_CYCLES     = 3'd0,  // cycles while busy
    PERF_ARRAY      = 3'd1,  // cycles with operands entering the array
    PERF_RD_HOST    = 3'd2,  // beats
    PERF_RD_HBM     = 3'd3,
    PERF_WR_HOST    = 3'd4,
    PERF_WR_HBM     = 3'd5,
    PERF_LOAD_BUSY  = 3'd6,
    PERF_STORE_BUSY = 3'd7
  } perf_e;

endpackage
