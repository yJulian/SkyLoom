# SPDX-License-Identifier: Apache-2.0
"""Hardware geometry and packing of matrices into buffer words.

A *container* is the 8 bit operand of one PE. It holds P = 1, 2, 4 or 8
elements along the K dimension, element 0 in the least significant bits.
"""
from dataclasses import dataclass

import numpy as np

from .isa import Prec


@dataclass(frozen=True)
class Geometry:
    rows: int = 32
    cols: int = 32
    abuf_words: int = 1024
    wbuf_words: int = 2048
    acc_rows: int = 256
    beat_bytes: int = 64

    @classmethod
    def from_csr(cls, config0, config1):
        return cls(rows=config0 & 0xFFFF, cols=config0 >> 16,
                   abuf_words=1 << (config1 & 0xFF), wbuf_words=1 << (config1 >> 8 & 0xFF),
                   acc_rows=1 << (config1 >> 16 & 0xFF), beat_bytes=1 << (config1 >> 24))


def ceil_div(a, b):
    return -(-a // b)


def _containers(x, bits, per_pe):
    """Packs the last axis (length n * per_pe) into n containers."""
    if bits == 1:
        x = x > 0  # +1 -> 1, -1 -> 0
    x = x.reshape(*x.shape[:-1], -1, per_pe).astype(np.int64) & ((1 << bits) - 1)
    # A8W4 weights use the low nibble only, all other formats fill 8 bits
    shifts = np.arange(per_pe) * (8 // per_pe)
    return (x << shifts).sum(-1).astype(np.uint8)



def pack_act_ws(a, prec: Prec, rows):
    """A[M, K] -> uint8[k_tiles, M, rows]: word m holds one slice of row m."""
    p = prec.per_pe
    a = _pad_for(prec, a, 1, rows * p)
    c = _containers(a, prec.a_bits, p)
    return c.reshape(a.shape[0], -1, rows).transpose(1, 0, 2)


def pack_act_os(a, prec: Prec, rows):
    """A[M, K] -> uint8[m_tiles, Kc, rows]: word k holds one column of A."""
    p = prec.per_pe
    a = _pad_for(prec, a, 1, p)
    a = np.pad(a, ((0, -a.shape[0] % rows), (0, 0)))
    c = _containers(a, prec.a_bits, p)
    return c.reshape(-1, rows, c.shape[1]).transpose(0, 2, 1)


def pack_weights(w, prec: Prec, cols, k_multiple):
    """W[K, N] -> uint8[n_tiles, Kc, cols]; the same layout for WS and OS."""
    p = prec.per_pe
    w = _pad_for(prec, w, 0, k_multiple * p)
    w = np.pad(w, ((0, 0), (0, -w.shape[1] % cols)))
    c = _containers(w.T, prec.w_bits, p)  # [N, Kc]
    return c.reshape(-1, cols, c.shape[1]).transpose(0, 2, 1)


def _pad_for(prec, x, axis, multiple):
    """Pads K. Binary operands have no zero: (+1) * (+1) adds exactly one per
    padded position, which the driver subtracts through the bias."""
    n = -x.shape[axis] % multiple
    widths = [(0, 0)] * x.ndim
    widths[axis] = (0, n)
    return np.pad(x, widths, constant_values=1 if prec == Prec.A1W1 else 0)


def split_w8(w):
    """Balanced digits: w = 16 * hi + lo with lo in [-8, 7]. Needs w <= 119."""
    w = np.asarray(w, dtype=np.int64)
    assert w.min() >= -128 and w.max() <= 119, "W8 weights must be in [-128, 119]"
    lo = ((w + 8) & 15) - 8
    return (w - lo) >> 4, lo


def requant(x, mult, shift, bits, unsigned):
    """Bit exact model of the PPU."""
    x = np.asarray(x, dtype=np.int64) * mult
    y = (x + ((1 << shift) >> 1)) >> shift
    if bits == 1:
        return np.where(y >= 0, 1, -1)
    lo, hi = (0, (1 << bits) - 1) if unsigned else (-(1 << (bits - 1)), (1 << (bits - 1)) - 1)
    return np.clip(y, lo, hi)
