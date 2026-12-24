<div align="center">

# SkyLoom

**A configurable systolic AI accelerator for heavily quantised networks,<br>from RTL to GDS on the open SKY130 process**

[![CI](https://github.com/yJulian/SkyLoom/actions/workflows/ci.yml/badge.svg)](https://github.com/yJulian/SkyLoom/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)
![SystemVerilog](https://img.shields.io/badge/RTL-SystemVerilog-1f6feb)
![cocotb](https://img.shields.io/badge/verified%20with-cocotb%202-2ea44f)
![SKY130](https://img.shields.io/badge/PDK-SKY130A-b8505a)
![LibreLane](https://img.shields.io/badge/flow-LibreLane%203-6f42c1)

<img src="docs/img/architecture.svg" alt="Block diagram of SkyLoom" width="900">

</div>

SkyLoom weaves activations and weights through an array of 32 x 32 processing elements,
like warp and weft on a loom, and multiplies matrices with 1, 2, 4 and 8 bit operands.
It is attached loosely, over **AXI** or **PCIe**, and works on its own
once the host has queued a program.

- **Built for low precision.** The same PE does 1, 2, 4 or 8 MACs per cycle: up to
  8192 MACs per cycle with binary operands.
- **Two dataflows.** Output stationary and weight stationary, selected per instruction.
- **Hard to starve.** 512 bit buses, separate host and HBM ports, and load, compute and
  store that overlap. Large products reach 81-84 % of the peak rate, measured end to end.
- **Software managed memory.** Weights that are used again stay on the chip, and hidden
  activations never leave it.
- **Tested as a system.** Trained networks classify handwritten digits through the full
  AXI and PCIe data paths, bit exact with the reference model.

## Quick start

You need [Verilator](https://verilator.org) (tested with 5.044) and [uv](https://docs.astral.sh/uv/).

```sh
make venv          # python environment with cocotb
make test N=4      # unit, integration and system tests
make lint HOST=pcie
make tile array    # RTL to GDS with LibreLane, takes several hours
```

Running a product from Python takes a few lines. The driver picks the tiling, places the
synchronisation tokens and manages the buffers:

```python
drv = await Driver.probe(bus)                               # AXI or PCIe
c   = await drv.matmul(a, w, Prec.A4W4, ws=True, key="fc1") # weights stay resident
y   = await drv.infer(batch, layers)                        # a whole MLP, one program
```

## How it works

### Precision

<img src="docs/img/precision.svg" alt="Operand packing in the four precisions" width="900">

Every PE receives two 8 bit containers per cycle and computes their dot product, so
halving the bit width doubles the throughput at the same bandwidth. Activations can be
signed or unsigned.

### Dataflow

<img src="docs/img/dataflows.svg" alt="Output stationary and weight stationary dataflow" width="900">

Both modes share one adder per PE, and all connections between PEs are registered and
local, so the critical path stays inside a PE. A larger array only adds clock skew.

### Memory

| Memory | Size (32 x 32) | Role |
|---|---|---|
| WBUF | 64 KiB | weights; the driver keeps blocks resident (LRU) |
| ABUF | 32 KiB | activations; also receives the output of the previous layer |
| Accumulator | 32 KiB | 32 bit sums and bias; one half computes while the other is read |
| HBM | external | weight store on a second 512 bit port, modelled with channels, banks and refresh |

Three units fetch, compute and store at the same time. They only synchronise through
dependency tokens, so a slow memory delays the units that need the data and no others.
The [architecture reference](docs/architecture.md) covers the instruction set, data
layouts and registers.

### Host interface

| Top level | Control | Data |
|---|---|---|
| [`pengine_axi_top`](rtl/top/pengine_axi_top.sv) | AXI4-Lite | AXI4 master, 512 bit |
| [`pengine_pcie_top`](rtl/top/pengine_pcie_top.sv) | BAR0 | bus master DMA, MSI |

The PCIe bridge is written from scratch for the transaction interface of the AMD
UltraScale+ hard block. It handles payload splitting, 32 outstanding reads and out of
order completions.

### Configuration

| Parameter | Default | |
|---|---|---|
| `ROWS`, `COLS` | 32, 32 | multiples of the tile size, may differ |
| `DATA_W` | 512 | host and HBM bus width (PCIe: 512 only) |
| `ABUF_WORDS`, `WBUF_WORDS`, `ACC_ROWS` | 1024, 2048, 256 | buffer depths |
| `TILE_R`, `TILE_C` | 4, 4 | size of the hardened macro |

8 x 8, 8 x 16 and 32 x 32 are part of the test suite.

## Results

### Throughput

Measured with the hardware counters of the 32 x 32 configuration, including DMA of all
inputs and results. Weights are already on the chip.

| Precision | Peak MACs/cycle | WS, AXI | OS, AXI | WS, PCIe | OS, PCIe |
|---|---|---|---|---|---|
| A8W4 | 1024 | 834 | 858 | 802 | 846 |
| A4W4 | 2048 | 1668 | 1715 | 1603 | 1692 |
| A2W2 | 4096 | 3335 | 3431 | 3206 | 3383 |
| A1W1 | 8192 | 6670 | 6862 | 6412 | 6766 |
| **Utilisation** | | **81 %** | **84 %** | **78 %** | **83 %** |

<sub>WS: 120 x 128·P x 128, OS: 128 x 256·P x 128, with P MACs per PE. The PCIe model does not
reproduce the timing of a real link and root complex.</sub>

### Inference

Two small MLPs, trained with quantisation awareness on the 8 x 8 digits data set, run as
one program per batch of 120 images.

| Network | Weights | Accuracy | Cycles per batch, AXI | PCIe |
|---|---|---|---|---|
| 64-64-10 | 4 bit | 97.2 % | 1286 | 1381 |
| 64-128-128-10 | ternary | 96.7 % | 3014 | 3109 |

<sub>360 test images. The networks are far too small to fill the array: most of the time is
pipeline latency between layers. They prove the data path, not the throughput.</sub>

### Silicon

**What has been taken how far:** the complete 32 x 32 PE array is a DRC and LVS clean layout
with closed timing, built from 64 copies of a hardened 4 x 4 tile. The rest of the
accelerator (requantisation, buffers, control, DMA) is synthesised to SKY130 cells at this size,
but not placed and routed, and its timing has not been analysed. A smaller 8 x 8 chip with
everything on it is being laid out, see below.

<table><tr>
<td width="50%"><img src="docs/img/array.png" alt="Layout of the 32 x 32 array: 8 x 8 tiles"></td>
<td width="50%"><img src="docs/img/pe_tile.png" alt="Layout of the 4 x 4 PE tile"></td>
</tr><tr>
<td align="center"><sub>32 x 32 array, 4.64 x 4.64 mm. Skew and deskew registers sit at the left, top and bottom edge.</sub></td>
<td align="center"><sub>4 x 4 PE tile, 480 x 480 µm</sub></td>
</tr></table>

| Sign-off, SKY130A `sky130_fd_sc_hd` | 4 x 4 tile | 32 x 32 array |
|---|---|---|
| Size | 0.23 mm² | 21.5 mm² |
| Peak MACs per cycle | 16 to 128 | 1024 to 8192 |
| Clock, met in all nine corners | 14 ns (71 MHz) | 16 ns (62.5 MHz) |
| Peak throughput at this clock | | 64 GMAC/s (A8W4) to 512 GMAC/s (A1W1) |
| Worst setup slack | +0.55 ns | +0.05 ns |
| Worst hold slack | +0.10 ns | +0.03 ns |
| DRC | 0 (Magic, KLayout) | 0 (KLayout) |
| LVS, XOR, antenna | 0 errors | 0 errors |
| Power (tt, default activity) | 31 mW | not analysed |
| Open: slew / capacitance limits | 421 / 5 | 278 / 99 |

<sub>The array is timed with the LIB models of the tile. The slew limit is the 0.75 ns target of
the flow; counts are for the worst corner. The array layout was built in resumed runs, and the
delay cells in `flow/array/eco_hold_32x32.json` were chosen for exactly this layout. After a
change, or a run from scratch, check hold again and update that list.</sub>

**The complete 8 x 8 chip** (`flow/chip`): 4 PE tiles, 40 KiB of OpenRAM macros (with twice the
accumulator depth of the table below), all logic and the AXI interface on 3.7 x 3.7 mm. The picture shows the real placement, coloured by function.
It is routed, sign-off is still in progress.

<img src="docs/img/floorplan_8x8.png" alt="Floorplan of the 8 x 8 chip, coloured by function: PE tiles in the middle, weight buffer at the top, activation buffer on the left, accumulators at the bottom, control on the right" width="900">

Intermediate state, with wires extracted from the layout:

| 8 x 8 chip | Now | Still to do |
|---|---|---|
| Clock | 22 ns (45 MHz), setup met in all nine corners (worst slack +0.045 ns) | check again on the final layout |
| Hold | missed by up to 0.06 ns at 12 endpoints, fast corners only | 38 delay cells inserted, to be verified |
| Routing | 2 shorts left | removed by the last routing run |
| Antenna | 1179 violating nets, 39 after two rounds of diodes | two more rounds |
| DRC, LVS, XOR | clean on an earlier trial layout with the same floorplan | repeat on the final layout |
| Slew / capacitance limits | 1401 / 1005 over the limit (worst corner) | review |

<sub>Logic cells lose their module names in synthesis; they get the colour of the unit they are
connected to most strongly, so borders between units are an estimate.
Drawn by `scripts/render_floorplan.py`.</sub>

Logic area after synthesis for the AXI top level, in mm² of standard cells. SRAM is
excluded, because the open PDK has no compiler for the wide memories used here.

| Array | Cells | PE array | Requantisation | Buffers' logic, control, DMA | Logic total | SRAM |
|---|---|---|---|---|---|---|
| 8 x 8 | 112 k | 0.53 | 0.33 | 0.36 | **1.22** | 32 KiB |
| 16 x 16 | 308 k | 2.13 | 0.66 | 0.45 | **3.24** | 64 KiB |
| 32 x 32 | 1009 k | 8.49 | 1.32 | 0.65 | **10.46** | 128 KiB |

With the 2 KiB OpenRAM macros available for SKY130, 128 KiB would add roughly 18 mm².

## Verification

| Level | What is checked |
|---|---|
| Unit | MAC (all weights, all modes), array timing contracts, accumulator, PPU, token dispatcher, HBM model |
| Integration | matrix products in all precisions and dataflows, odd shapes, bias, 8 bit weights, reconfiguration, weight reuse and eviction, bus stalls, error flags |
| System | digit classification and throughput, through AXI and PCIe |

Integration and system tests run unchanged on both top levels. The PCIe tests use the root
complex and hard IP models of [cocotbext-pcie](https://github.com/alexforencich/cocotbext-pcie),
including enumeration and MSI. SRAM models return garbage on read-during-write, so a missing
token shows up as a wrong result.

## Repository

```
rtl/      core (PE, array)  mem  dma  ctrl  pcie  top
sim/      HBM model and simulation wrappers
sw/       python driver: ISA, data layout, lowering
tb/       cocotb tests: unit, integration, system
models/   training script and quantised networks
flow/     LibreLane and synthesis setups
docs/     architecture reference, results
```

## Limitations

- The layout of a complete 8 x 8 chip with SRAM macros (`flow/chip`) is work in progress: it
  is routed, but not signed off yet.
- Modules, packages and the driver still carry the working title `pengine`.
- The driver lowers matrix products and MLPs. Convolutions have to be expressed as matrix
  products by the caller.
- Requantisation uses one scale per layer.
- 8 bit weights take two passes, are limited to [-128, 119] and cannot use the hardware bias.
- PCIe is verified against a model only. It has not been tested on an FPGA, and an ASIC
  would need a controller and PHY that do not exist for SKY130.

## License

[Apache 2.0](LICENSE)
