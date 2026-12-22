# SPDX-License-Identifier: Apache-2.0
"""Matrix products through the complete data path: host memory -> DMA ->
scratchpads -> array -> accumulator -> DMA -> host memory. The same tests run
on the AXI and on the PCIe top level."""
import cocotb
import numpy as np

from pengine import Driver, Prec, layout
from tb.common.platform import make
from tb.common.util import random_operands, rng


async def check(drv, a, w, prec, **kw):
    bias = kw.get("bias")
    got = await drv.matmul(a, w, prec, **kw)
    np.testing.assert_array_equal(got, a @ w + (0 if bias is None else bias))


@cocotb.test()
async def csr_access(dut):
    p = await make(dut)
    drv = await Driver.probe(p)
    dut._log.info("geometry: %s", drv.g)
    assert await p.csr_read(0x04) == 0x00010000
    assert await p.csr_read(0x14) == 0
    await p.csr_write(0x20, 0xDEADBEEF)
    assert await p.csr_read(0x20) == 0xDEADBEEF
    assert await p.csr_read(0xFC) == 0


@cocotb.test()
@cocotb.parametrize(ws=[True, False], prec=list(Prec))
async def matmul(dut, ws, prec):
    """Shapes that do not divide evenly, larger than one tile in M, K and N."""
    drv = await Driver.probe(await make(dut))
    r, g = rng(int(prec) + 10 * ws), drv.g
    k = g.rows * prec.per_pe + 3
    a, w = random_operands(r, prec, g.rows + 5, k, g.cols + 3)
    await check(drv, a, w, prec, ws=ws)
    a, w = random_operands(r, prec, 7, k, g.cols * 2 + 1, a_unsigned=True)
    await check(drv, a, w, prec, ws=ws, a_unsigned=True,
                bias=r.integers(-10**6, 10**6, w.shape[1]))


@cocotb.test()
@cocotb.parametrize(ws=[True, False])
async def int8_weights(dut, ws):
    """8 bit weights as two nibble passes joined in the accumulator."""
    drv = await Driver.probe(await make(dut))
    r, g = rng(5), drv.g
    a = r.integers(-128, 128, (9, g.rows + 4))
    w = r.integers(-128, 120, (g.rows + 4, g.cols + 2))
    await check(drv, a, w, Prec.A8W4, ws=ws)


@cocotb.test()
async def mixed_sequence(dut):
    """Reconfigures dataflow and precision between products on a live device."""
    drv = await Driver.probe(await make(dut))
    r, g = rng(6), drv.g
    for i in range(8):
        prec, ws = Prec(int(r.integers(0, 4))), bool(r.integers(0, 2))
        m, k, n = (int(r.integers(1, 2 * x + 2)) for x in (g.rows, g.rows, g.cols))
        a, w = random_operands(r, prec, m, k, n)
        await check(drv, a, w, prec, ws=ws)


@cocotb.test()
async def weight_reuse_and_hbm(dut):
    """Weights live in HBM, are fetched once and then stay in the WBUF."""
    drv = await Driver.probe(await make(dut))
    r, g = rng(7), drv.g
    a, w = random_operands(r, Prec.A4W4, 12, 2 * g.rows * 2, g.cols * 2)
    blocks, _ = drv.layer_blocks(w, Prec.A4W4)
    await drv.upload_to_hbm("w0", blocks)
    await drv.perf(clear=True)
    await check(drv, a, w, Prec.A4W4, key="w0")
    first = await drv.perf(clear=True)
    await check(drv, a + 0, w, Prec.A4W4, key="w0")
    second = await drv.perf(clear=True)
    dut._log.info("first %s", first)
    dut._log.info("second %s", second)
    assert first["rd_hbm"] == w.size // 2 // g.beat_bytes
    assert second["rd_hbm"] == 0 and drv.cache.hits == 2
    assert second["cycles"] < first["cycles"]


@cocotb.test()
async def weight_eviction(dut):
    """More weights than WBUF space: blocks are replaced while others run."""
    drv = await Driver.probe(await make(dut))
    r, g = rng(8), drv.g
    drv.cache.words = 5 * g.rows
    for i in range(3):
        a, w = random_operands(r, Prec.A4W4, 6, 2 * g.rows * 2, g.cols * 4)
        await check(drv, a, w, Prec.A4W4, key=f"w{i % 2}{i}")
    assert drv.cache.misses == 12


@cocotb.test()
async def unnamed_weights_are_not_cached(dut):
    """Regression: a buffer modified in place must not hit the weight cache."""
    drv = await Driver.probe(await make(dut))
    r, g = rng(9), drv.g
    a, w = random_operands(r, Prec.A4W4, 5, g.rows, g.cols)
    for _ in range(3):
        await check(drv, a, w, Prec.A4W4)
        w[:] = random_operands(r, Prec.A4W4, 5, g.rows, g.cols)[1]
    assert not drv.cache.blocks
