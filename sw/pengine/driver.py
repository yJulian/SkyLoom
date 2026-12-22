# SPDX-License-Identifier: Apache-2.0
"""Lowers matrix products and small networks to PEngine programs and runs them.

The driver is transport agnostic. `bus` provides
    async csr_read(offset) -> int
    async csr_write(offset, value)
    async push(word128)                 one instruction
    async mem_write(address, bytes)     host memory
    async mem_read(address, n) -> bytes
    async wait_irq()
"""
import itertools
from collections import OrderedDict
from dataclasses import dataclass
from typing import Optional

import numpy as np

from . import layout as L
from .isa import Buf, Mem, Prec, Program, Unit

CSR_ID, CSR_CONFIG0, CSR_CONFIG1, CSR_CTRL = 0x00, 0x08, 0x0C, 0x10
CSR_STATUS, CSR_IRQ_STATUS, CSR_IRQ_EN, CSR_QFREE, CSR_PERF = 0x14, 0x18, 0x1C, 0x30, 0x40
BIAS_ROWS = 8  # rows at the end of each accumulator half that hold bias vectors
PERF_NAMES = ("cycles", "array", "rd_host", "rd_hbm", "wr_host", "wr_hbm", "load_busy", "store_busy")


@dataclass
class Layer:
    """Fully connected layer: y = requant(x @ w + b)."""
    w: np.ndarray                      # [K, N]
    b: Optional[np.ndarray] = None     # [N]
    prec: Prec = Prec.A4W4
    mult: int = 1
    shift: int = 0
    out_prec: Optional[Prec] = None    # None: return raw 32 bit results
    name: str = ""


class WeightCache:
    """Software managed residency of weight blocks in the WBUF (LRU)."""

    def __init__(self, words):
        self.words = words
        self.blocks = OrderedDict()  # key -> (address, size)
        self.hits = self.misses = 0

    def lookup(self, key):
        if key in self.blocks:
            self.blocks.move_to_end(key)
            self.hits += 1
            return self.blocks[key][0]
        return None

    def forget(self, name):
        for key in [k for k in self.blocks if k[0] == name]:
            del self.blocks[key]

    def allocate(self, key, size):
        """Returns (address, evicted). First fit, evicting in LRU order."""
        assert size <= self.words, "weight block exceeds the WBUF"
        self.misses += 1
        evicted = False
        while True:
            pos = 0
            for addr, n in sorted(self.blocks.values()):
                if addr - pos >= size:
                    break
                pos = max(pos, addr + n)
            if pos + size <= self.words:
                self.blocks[key] = (pos, size)
                return pos, evicted
            self.blocks.popitem(last=False)
            evicted = True


class Driver:
    def __init__(self, bus, geometry: L.Geometry, heap=0x10_0000, hbm=0):
        self.bus = bus
        self.g = geometry
        self.heap0 = self.heap = heap
        self.hbm = hbm
        self.cache = WeightCache(geometry.wbuf_words)
        self.half_rows = geometry.acc_rows // 2 - BIAS_ROWS  # result rows per half
        self.row_align = max(1, geometry.beat_bytes // (geometry.cols * 4))
        self.bias_slots = (OrderedDict(), OrderedDict())
        self.hbm_blocks = {}  # weight key -> HBM address
        self._anonymous = itertools.count()

    @classmethod
    async def probe(cls, bus, **kw):
        ident = await bus.csr_read(CSR_ID)
        assert ident == 0x50454E47, f"unexpected device id {ident:#x}"
        geo = L.Geometry.from_csr(await bus.csr_read(CSR_CONFIG0), await bus.csr_read(CSR_CONFIG1))
        await bus.csr_write(CSR_IRQ_EN, 1)
        return cls(bus, geo, **kw)

    # ------------------------------------------------------------ host memory
    def alloc(self, nbytes):
        addr = self.heap
        self.heap += L.ceil_div(nbytes, 4096) * 4096
        return addr

    async def place(self, array):
        data = array.tobytes()
        data += bytes(-len(data) % self.g.beat_bytes)
        addr = self.alloc(len(data))
        await self.bus.mem_write(addr, data)
        return addr, len(data) // self.g.beat_bytes

    # -------------------------------------------------------------- execution
    async def run(self, prog: Program):
        prog.finish()
        free = 0
        for word in prog.words():
            while free == 0:
                free = await self.bus.csr_read(CSR_QFREE)
            await self.bus.push(word)
            free -= 1
        await self.bus.wait_irq()
        await self.bus.csr_write(CSR_IRQ_STATUS, 1)
        status = await self.bus.csr_read(CSR_STATUS)
        assert status == 0, f"device status {status:#x}"

    async def perf(self, clear=False):
        out = {n: await self.bus.csr_read(CSR_PERF + 4 * i) for i, n in enumerate(PERF_NAMES)}
        if clear:
            await self.bus.csr_write(CSR_CTRL, 1)
        return out

    # ---------------------------------------------------------------- weights
    def _words_to_beats(self, words, word_bytes):
        return L.ceil_div(words * word_bytes, self.g.beat_bytes)

    async def _weights(self, prog, key, block):
        """Makes a weight block [Kc, cols] resident and returns its address."""
        addr = self.cache.lookup(key)
        if addr is not None:
            return addr
        per_beat = max(1, self.g.beat_bytes // self.g.cols)
        size = L.ceil_div(block.shape[0], per_beat) * per_beat
        addr, evicted = self.cache.allocate(key, size)
        if evicted:  # the old block may still be in use
            prog.sync(Unit.EXEC, Unit.LOAD)
        beats = self._words_to_beats(size, self.g.cols)
        if key in self.hbm_blocks:
            src, mem = self.hbm_blocks[key], Mem.HBM
        else:
            src, mem = (await self.place(block))[0], Mem.HOST
        prog.load(Buf.WBUF, addr * self.g.cols // self.g.beat_bytes, src, beats, mem)
        prog.sync(Unit.LOAD, Unit.EXEC)
        return addr

    async def upload_to_hbm(self, name, blocks):
        """Copies weight blocks host -> ABUF -> HBM. Clobbers the ABUF."""
        g = self.g
        for i, block in enumerate(blocks):
            key = (name, i)
            src, beats = await self.place(block)
            self.hbm_blocks[key] = self.hbm
            step = g.abuf_words * g.rows // g.beat_bytes
            for off in range(0, beats, step):
                n = min(step, beats - off)
                prog = Program()
                prog.load(Buf.ABUF, 0, src + off * g.beat_bytes, n)
                prog.sync(Unit.LOAD, Unit.STORE)
                prog.store(Buf.ABUF, 0, self.hbm + off * g.beat_bytes, n, Mem.HBM)
                await self.run(prog)
            self.hbm += L.ceil_div(beats * g.beat_bytes, 4096) * 4096

    def layer_blocks(self, w, prec, ws=True):
        """Weight blocks of a layer, one per output tile. 8 bit weights
        (|w| > 7 with A8W4) become a high and a low nibble plane."""
        planes = [w]
        if prec == Prec.A8W4 and (w.min() < -8 or w.max() > 7):
            planes = list(L.split_w8(w))
        packed = [L.pack_weights(p, prec, self.g.cols, self.g.rows if ws else 1) for p in planes]
        return [np.concatenate([p[n] for p in packed]) for n in range(packed[0].shape[0])], len(planes)

    # --------------------------------------------------- accumulator handling
    async def _place_tiles(self, acts):
        """Places activation tiles [t, words, rows], each padded to whole beats.
        Returns (address, beats per tile, words per tile)."""
        align = max(1, self.g.beat_bytes // self.g.rows)
        stride = L.ceil_div(acts.shape[1], align) * align
        acts = np.pad(acts, ((0, 0), (0, stride - acts.shape[1]), (0, 0)))
        addr, beats = await self.place(acts)
        return addr, beats // acts.shape[0], stride

    def _load_tile(self, prog, src, abuf, t):
        """Fetches one tile right before its first use, so that the DMA runs
        ahead of the array instead of delaying it."""
        addr, beats, stride = src
        g = self.g
        prog.load(Buf.ABUF, (abuf + t * stride) * g.rows // g.beat_bytes,
                  addr + t * beats * g.beat_bytes, beats)
        prog.sync(Unit.LOAD, Unit.EXEC)

    async def _bias(self, prog, name, n, bias, half):
        """Makes bias vector n resident in the reserved rows of an accumulator
        half and returns its row address. Tiles read the bias from the half
        they write to, so the read-out of the other half is never disturbed."""
        g = self.g
        slots, key = self.bias_slots[half], (name, n)
        if key in slots:
            slots.move_to_end(key)
            return slots[key]
        if len(slots) < BIAS_ROWS // self.row_align:
            used = set(slots.values())
            row = next(r for r in range(self.half_rows, g.acc_rows // 2, self.row_align)
                       if r + half * g.acc_rows // 2 not in used) + half * g.acc_rows // 2
        else:  # the oldest vector may still be in use
            row = slots.popitem(last=False)[1]
            prog.sync(Unit.EXEC, Unit.LOAD)
        slots[key] = row
        part = np.zeros(g.cols, np.int32)
        src = bias[n * g.cols:(n + 1) * g.cols]
        part[:len(src)] = src
        addr, beats = await self.place(part)
        prog.load(Buf.ACC, row * g.cols * 4 // g.beat_bytes, addr, beats)
        prog.sync(Unit.LOAD, Unit.EXEC)
        return row

    def _acc_half(self, prog, tile):
        """Double buffering: tile i waits until tile i-2 has been read out."""
        if tile >= 2:
            prog.pop(Unit.STORE, Unit.EXEC)
        return (tile % 2) * self.g.acc_rows // 2

    @staticmethod
    def _bias_with_padding(bias, n_out, pad):
        if bias is None and not pad:
            return None
        b = np.zeros(n_out, np.int64) if bias is None else np.asarray(bias, np.int64)
        return (b - pad).astype(np.int32)

    # ---------------------------------------------------------- matrix product
    async def matmul(self, a, w, prec, ws=True, a_unsigned=False, bias=None, key=None):
        """Returns a @ w + bias as int32. `key` names weights that may stay
        resident in the WBUF between calls."""
        a, w = np.asarray(a), np.asarray(w)
        assert a.shape[1] == w.shape[0]
        # never derive the key from id(w): python reuses ids of freed arrays
        name = key if key is not None else ("anonymous", next(self._anonymous))
        self.heap = self.heap0
        prog = Program()
        out = await (self._matmul_ws if ws else self._matmul_os)(
            prog, a, w, prec, a_unsigned, bias, name)
        await self.run(prog)
        if key is None:
            self.cache.forget(name)
        if bias is not None or prec == Prec.A1W1:  # may differ in the next call
            for slots in self.bias_slots:
                slots.clear()
        return await self._collect(out, a.shape[0], w.shape[1])

    async def _matmul_ws(self, prog, a, w, prec, uns, bias, key):
        g = self.g
        m_total, k_total = a.shape
        acts = L.pack_act_ws(a, prec, g.rows)          # [kt, M, rows]
        kt = acts.shape[0]
        blocks, planes = self.layer_blocks(w, prec)
        pad = kt * g.rows * prec.per_pe - k_total if prec == Prec.A1W1 else 0
        bias = self._bias_with_padding(bias, w.shape[1], pad)
        align = max(1, g.beat_bytes // g.rows)
        m_step = min(self.half_rows, g.abuf_words // kt // align * align)
        out, tile = [], 0
        for m0 in range(0, m_total, m_step):
            part = acts[:, m0:m0 + m_step]
            m = part.shape[1]
            if m0:
                prog.sync(Unit.EXEC, Unit.LOAD)
            src = await self._place_tiles(part)
            for n, block in enumerate(blocks):
                acc = self._acc_half(prog, tile)
                row = None if bias is None else await self._bias(prog, key, n, bias, tile % 2)
                wb = await self._weights(prog, (key, n), block)
                self._ws_tiles(prog, prec, uns, 0, src[2], wb, acc, m, kt, planes, row,
                               src if n == 0 else None)
                out.append((m0, n, m, self._store_acc(prog, acc, m)))
                tile += 1
        return out

    def _ws_tiles(self, prog, prec, uns, abuf, stride, wb, acc, m, kt, planes, bias_row, src=None):
        assert bias_row is None or planes == 1, "bias would be scaled by the nibble shift"
        for pl in range(planes):
            for k in range(kt):
                if src and pl == 0:
                    self._load_tile(prog, src, abuf, k)
                prog.exec(True, prec, abuf + k * stride, wb + (pl * kt + k) * self.g.rows, acc, m,
                          a_unsigned=uns, accumulate=pl > 0 or k > 0, shl4=pl == 1 and k == 0,
                          bias=bias_row if pl == k == 0 else None)

    def _store_acc(self, prog, acc, rows):
        g = self.g
        beats = self._words_to_beats(rows, g.cols * 4)
        dst = self.alloc(beats * g.beat_bytes)
        prog.sync(Unit.EXEC, Unit.STORE)
        prog.store(Buf.ACC, acc * g.cols * 4 // g.beat_bytes, dst, beats)
        prog.push(Unit.STORE, Unit.EXEC)
        return dst

    async def _matmul_os(self, prog, a, w, prec, uns, bias, key):
        g = self.g
        acts = L.pack_act_os(a, prec, g.rows)          # [mt, Kc, rows]
        mt, kc = acts.shape[:2]
        blocks, planes = self.layer_blocks(w, prec, ws=False)
        pad = kc * prec.per_pe - a.shape[1]
        bias = self._bias_with_padding(bias, w.shape[1], pad if prec == Prec.A1W1 else 0)
        assert not (bias is not None and planes == 2)
        align = max(1, g.beat_bytes // g.rows)
        kc_al = L.ceil_div(kc, align) * align
        assert kc_al <= g.abuf_words, "K exceeds the ABUF"
        out, tile = [], 0
        per_load = g.abuf_words // kc_al
        for m0 in range(0, mt, per_load):
            part = acts[m0:m0 + per_load]
            if m0:
                prog.sync(Unit.EXEC, Unit.LOAD)
            src = await self._place_tiles(part)
            for n, block in enumerate(blocks):
                for i in range(part.shape[0]):
                    rows = min(g.rows, a.shape[0] - (m0 + i) * g.rows)
                    acc = self._acc_half(prog, tile)
                    row = None if bias is None else await self._bias(prog, key, n, bias, tile % 2)
                    wb = await self._weights(prog, (key, n), block)
                    if n == 0:
                        self._load_tile(prog, src, 0, i)
                    for pl in range(planes):
                        prog.exec(False, prec, i * kc_al, wb + pl * kc, acc, kc, nrows=rows,
                                  a_unsigned=uns, accumulate=pl > 0, shl4=pl == 1, bias=row)
                    out.append(((m0 + i) * g.rows, n, rows, self._store_acc(prog, acc, rows)))
                    tile += 1
        return out

    async def _collect(self, out, m, n):
        c = np.zeros((m, L.ceil_div(n, self.g.cols) * self.g.cols), np.int32)
        for m0, nt, rows, addr in out:
            raw = await self.bus.mem_read(addr, rows * self.g.cols * 4)
            c[m0:m0 + rows, nt * self.g.cols:(nt + 1) * self.g.cols] = \
                np.frombuffer(raw, np.int32).reshape(rows, self.g.cols)
        return c[:, :n]

    # -------------------------------------------------------- network inference
    async def infer(self, x, layers):
        """Runs a multi layer perceptron on a batch x [M, K] of unsigned
        activations. Hidden activations never leave the chip."""
        g = self.g
        m = x.shape[0]
        assert m <= self.half_rows
        self.heap = self.heap0
        prog = Program()

        acts = L.pack_act_ws(x, layers[0].prec, g.rows)
        src = await self._place_tiles(acts)
        stride = src[2]                # words per activation tile, for all layers
        abuf, end = 0, acts.shape[0] * stride
        out, tile = [], 0

        for i, layer in enumerate(layers):
            group = g.rows * layer.prec.per_pe
            assert layer.prec != Prec.A1W1 or layer.w.shape[0] % group == 0
            kt = L.ceil_div(layer.w.shape[0], group)
            blocks, planes = self.layer_blocks(layer.w, layer.prec)
            last = layer.out_prec is None
            if not last:
                ngroup = g.rows * layer.out_prec.per_pe
                assert ngroup % g.cols == 0
                size = L.ceil_div(layer.w.shape[1], ngroup) * stride
                nxt = end if end + size <= g.abuf_words else 0
                assert nxt == end or size <= abuf, "activations exceed the ABUF"
            for n, block in enumerate(blocks):
                acc = self._acc_half(prog, tile)
                row = None if layer.b is None else \
                    await self._bias(prog, layer.name or i, n, layer.b, tile % 2)
                wb = await self._weights(prog, (layer.name or i, n), block)
                self._ws_tiles(prog, layer.prec, True, abuf, stride, wb, acc, m, kt, planes,
                               row, src if i == n == 0 else None)
                if last:
                    out.append((0, n, m, self._store_acc(prog, acc, m)))
                else:
                    word, elem = divmod(n * g.cols, ngroup)
                    prog.sync(Unit.EXEC, Unit.STORE)
                    prog.requant(layer.out_prec, acc, nxt + word * stride, m, layer.mult, layer.shift,
                                 slot=elem // g.cols)
                    prog.push(Unit.STORE, Unit.EXEC)
                tile += 1
            if not last:
                prog.sync(Unit.STORE, Unit.EXEC)  # activations of the next layer are ready
                abuf, end = nxt, nxt + size
        await self.run(prog)
        return await self._collect(out, m, layers[-1].w.shape[1])


def reference(x, layers):
    """Bit exact numpy model of Driver.infer."""
    for layer in layers:
        y = np.asarray(x, np.int64) @ np.asarray(layer.w, np.int64)
        if layer.b is not None:
            y = y + layer.b
        x = y if layer.out_prec is None else L.requant(
            y, layer.mult, layer.shift, layer.out_prec.a_bits, unsigned=True)
    return x
