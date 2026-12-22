# Architecture reference

This document covers what software and RTL developers need beyond the overview in
the [README](../README.md). The authoritative definitions are in
[`pengine_pkg.sv`](../rtl/pkg/pengine_pkg.sv); [`isa.py`](../sw/pengine/isa.py)
mirrors them.

## Execution model

Three units run concurrently and take instructions from their own queue:

| Unit | Instructions | Resources |
|---|---|---|
| Load | `LOAD` | AXI read channels, buffer write ports |
| Execute | `EXEC` | array, ABUF/WBUF read ports, accumulator write port |
| Store | `REQUANT`, `STORE` | PPU, AXI write channels, accumulator read port |

Order **between** units is only enforced by tokens. Each instruction can wait for a
token from its neighbour (`pop_prev`, `pop_next`) before it starts, and send one
(`push_prev`, `push_next`) when it has finished. There is no other hazard detection:
software must place a token wherever two units touch the same memory.
`Program.sync(a, b)` does this bookkeeping.

```mermaid
sequenceDiagram
    participant L as Load
    participant E as Execute
    participant S as Store
    L->>L: LOAD activations, tile 0
    L-->>E: token
    par
        E->>E: EXEC tile 0 (accumulator half 0)
    and
        L->>L: LOAD activations, tile 1
    end
    L-->>E: token
    E-->>S: token
    par
        E->>E: EXEC tile 1 (accumulator half 1)
    and
        S->>S: REQUANT / STORE half 0
    end
    S-->>E: token, half 0 is free
```

## Instructions

Instructions are 128 bit wide. Write the four words to `0x20`..`0x2C`; the write to
`0x2C` pushes the instruction. Over PCIe a single 16 byte write does the same.

Common header:

| Bits | Field |
|---|---|
| 2:0 | opcode: 0 `NOP`, 1 `LOAD`, 2 `EXEC`, 3 `REQUANT`, 4 `STORE` |
| 3 / 4 | wait for a token from the previous / next unit |
| 5 / 6 | send a token to the previous / next unit |
| 7 | raise an interrupt on completion |

`NOP` selects its unit with bits 9:8 (0 load, 1 execute, 2 store).

| Bits | `LOAD` / `STORE` | `EXEC` | `REQUANT` |
|---|---|---|---|
| 15:8 | 9:8 buffer (0 ABUF, 1 WBUF, 2 ACC), 10 memory (0 host, 1 HBM) | 8 WS, 10:9 precision, 11 unsigned a, 12 accumulate, 13 keep weights, 14 shift accumulator left by 4, 15 add bias row | 9:8 output precision, 11 unsigned, 15:12 slot |
| 31:16 | buffer address (beats) | ABUF address (words) | accumulator row |
| 47:32 | length (beats) | WBUF address (words) | ABUF address (words) |
| 63:48 | - | accumulator row | number of rows |
| 79:64 | external address | length: K groups (OS), rows M (WS) | multiplier |
| 95:80 | external address | OS: result rows to keep | 85:80 shift |
| 111:96 | external address | bias row | - |

External addresses must be aligned to the bus width.

## Data layout

A *container* is the 8 bit operand of one PE with P = 1, 2, 4 or 8 elements along K.

| Buffer | Word | WS | OS |
|---|---|---|---|
| ABUF | ROWS containers | word m: row m of A, one slice of K | word k: K group k for ROWS rows of A |
| WBUF | COLS containers | word k: K group k for COLS columns of W | the same |
| ACC | COLS x 32 bit | row m of the result | the same |

`REQUANT` writes the WS input layout. A row of COLS results has COLS x bits, which is
a fraction of an ABUF word; `slot` selects the position. This is why consecutive WS
layers run without external memory traffic.

**8 bit weights.** `w = 16 * hi + lo` with `lo` in [-8, 7]. The first pass computes
`a * hi`, the second one adds `a * lo` with the accumulator shifted left by 4. Weights
must be at most 119, and the hardware bias cannot be used in this mode.

**Binary.** Bit 1 is +1 and bit 0 is -1. There is no zero, so padding K with (+1, +1)
adds one per position; the driver subtracts it through the bias.

**Range.** Partial sums have 24 bit. The largest term is 255 * 8, so one `EXEC` may
cover at least 4096 K groups; the accumulator itself has 32 bit.

## Array timing

| | Cycles per tile | Condition |
|---|---|---|
| OS | K + ROWS - 1 | the drain front moves away as fast as the next wavefront arrives |
| WS | M | M > 2 ROWS + 2, otherwise the weight load dominates |

## Registers

| Offset | Name | |
|---|---|---|
| 0x00 | ID | `0x50454E47` |
| 0x04 | VERSION | |
| 0x08 | CONFIG0 | 31:16 COLS, 15:0 ROWS |
| 0x0C | CONFIG1 | log2 of: 31:24 bytes per beat, 23:16 ACC rows, 15:8 WBUF words, 7:0 ABUF words |
| 0x10 | CTRL | bit 0 clears the counters |
| 0x14 | STATUS | 0 busy, 1 queue overflow, 2 bus error, 3 bad opcode (1..3: write 1 to clear) |
| 0x18 / 0x1C | IRQ_STATUS / IRQ_EN | |
| 0x20-0x2C | INSTR | |
| 0x30 | QFREE | free queue entries; pushing into a full queue sets the overflow flag |
| 0x34 | RETIRED | completed instructions |
| 0x40-0x5C | PERF | busy cycles, array cycles, beats read host / HBM, beats written host / HBM, load busy, store busy |

## PCIe

`pengine_pcie_top` connects to the 512 bit CQ/CC/RQ/RC streams of the AMD UltraScale+
integrated block. The bridge splits AXI bursts by maximum payload and maximum read
request size, keeps up to 32 reads outstanding, reorders completions by tag, and
signals completion with MSI vector 0. BAR0 (4 KiB) maps the registers. MMIO requests of
up to 8 dwords are supported.

An ASIC version would need a PCIe controller and PHY. Neither exists for SKY130, so
this top level is verified in simulation but not hardened.
