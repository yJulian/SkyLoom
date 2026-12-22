# SPDX-License-Identifier: Apache-2.0
import os

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

SEED = int(os.environ.get("PENGINE_SEED", "1"))
PERIOD = int(os.environ.get("PENGINE_CLK_NS", "2"))  # SRAM macros need a realistic clock


def rng(salt=0):
    return np.random.default_rng([SEED, salt])


async def start(dut, clk="clk_i", rst="rst_ni", period=PERIOD):
    """Starts the clock and applies reset. All other inputs must be set before."""
    cocotb.start_soon(Clock(getattr(dut, clk), period, unit="ns").start())
    getattr(dut, rst).value = 0
    await ClockCycles(getattr(dut, clk), 5)
    getattr(dut, rst).value = 1
    await RisingEdge(getattr(dut, clk))


def sx(value, bits):
    value = int(value) & ((1 << bits) - 1)
    return value - (1 << bits) if value >> (bits - 1) else value


def pack(values, bits):
    out = 0
    for i, v in enumerate(values):
        out |= (int(v) & ((1 << bits) - 1)) << (bits * i)
    return out


def unpack(value, bits, n, signed=True):
    value = int(value)
    out = [(value >> (bits * i)) & ((1 << bits) - 1) for i in range(n)]
    return [sx(v, bits) for v in out] if signed else out


def random_operands(r, prec, m, k, n, a_unsigned=False):
    """Random A[m, k], W[k, n] covering the full range of a precision."""
    if prec == 3:
        return r.choice([-1, 1], (m, k)), r.choice([-1, 1], (k, n))
    ab, wb = prec.a_bits, prec.w_bits
    a = r.integers(0, 1 << ab, (m, k)) if a_unsigned else \
        r.integers(-(1 << (ab - 1)), 1 << (ab - 1), (m, k))
    return a, r.integers(-(1 << (wb - 1)), 1 << (wb - 1), (k, n))
