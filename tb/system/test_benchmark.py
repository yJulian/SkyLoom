# SPDX-License-Identifier: Apache-2.0
"""Sustained throughput of large products, measured with the hardware counters.
Results are verified as well. `cold` includes fetching the weights."""
import json

import cocotb
import numpy as np

from pengine import Driver, Prec
from tb.common.platform import make
from tb.common.util import random_operands, rng


@cocotb.test()
@cocotb.parametrize(ws=[True, False], prec=list(Prec))
async def throughput(dut, ws, prec):
    drv = await Driver.probe(await make(dut))
    g, p = drv.g, prec.per_pe
    # about 16 k array cycles worth of data would be nicer, this is enough to
    # hide the start-up latency: 16 tiles in both dataflows
    if ws:
        m, k, n = drv.half_rows, 4 * g.rows * p, 4 * g.cols
    else:
        m, k, n = 4 * g.rows, 256 * p, 4 * g.cols
    a, w = random_operands(rng(prec), prec, m, k, n)
    out = {}
    for run in ("cold", "warm"):
        await drv.perf(clear=True)
        got = await drv.matmul(a, w, prec, ws=ws, key="bench")
        perf = await drv.perf()
        np.testing.assert_array_equal(got, a @ w)
        ideal = m * k * n / (g.rows * g.cols * p)
        out[run] = dict(cycles=perf["cycles"], utilisation=round(ideal / perf["cycles"], 3),
                        macs_per_cycle=round(m * k * n / perf["cycles"]))
    dut._log.info("BENCH %s", json.dumps(dict(host=dut._name, dataflow="WS" if ws else "OS",
                                              prec=prec.name, shape=[m, k, n], **out)))
