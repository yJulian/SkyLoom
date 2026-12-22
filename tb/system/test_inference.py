# SPDX-License-Identifier: Apache-2.0
"""Full system: trained networks classify handwritten digits.

Weights are copied to the HBM once. The network then runs as one program: the
input batch comes from host memory, hidden activations stay in the ABUF, and
only the logits return to the host."""
import json
import pathlib

import cocotb
import numpy as np

from models.train_digits import load
from pengine import Driver
from pengine.driver import reference
from tb.common.platform import make

MODELS = pathlib.Path(__file__).parents[2] / "models"


@cocotb.test()
@cocotb.parametrize(model=["digits_a4w4", "digits_a2w2"])
async def classify(dut, model):
    layers, x, y = load(MODELS / f"{model}.npz")
    images = 360
    drv = await Driver.probe(await make(dut))
    batch = 120 if drv.g.rows == 32 else 60  # hidden activations have to fit into the ABUF
    for layer in layers:
        await drv.upload_to_hbm(layer.name, drv.layer_blocks(layer.w, layer.prec)[0])

    macs = batch * sum(l.w.size for l in layers)
    peak = drv.g.rows * drv.g.cols * layers[0].prec.per_pe
    correct, runs = 0, []
    for i in range(images // batch):
        xb, yb = x[i * batch:(i + 1) * batch], y[i * batch:(i + 1) * batch]
        await drv.perf(clear=True)
        logits = await drv.infer(xb, layers)
        perf = await drv.perf()
        np.testing.assert_array_equal(logits, reference(xb, layers))
        correct += int((logits.argmax(1) == yb).sum())
        perf["macs_per_cycle"] = round(macs / perf["cycles"], 1)
        runs.append(perf)
        dut._log.info("batch %d: %s", i, perf)

    acc = correct / images
    dut._log.info("RESULT %s", json.dumps(dict(
        model=model, host=dut._name, accuracy=round(acc, 4), images=images, macs=macs,
        peak_macs_per_cycle=peak, cold=runs[0], warm=runs[-1])))
    assert acc > 0.9
    assert runs[0]["rd_hbm"] > 0 and runs[1]["rd_hbm"] == 0, "weights must stay resident"
