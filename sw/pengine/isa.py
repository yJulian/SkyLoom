# SPDX-License-Identifier: Apache-2.0
"""Instruction encoding (mirrors rtl/pkg/pengine_pkg.sv) and program builder."""
from dataclasses import dataclass
from enum import IntEnum


class Op(IntEnum):
    NOP = 0
    LOAD = 1
    EXEC = 2
    REQUANT = 3
    STORE = 4


class Unit(IntEnum):
    LOAD = 0
    EXEC = 1
    STORE = 2


class Buf(IntEnum):
    ABUF = 0
    WBUF = 1
    ACC = 2


class Mem(IntEnum):
    HOST = 0
    HBM = 1


class Prec(IntEnum):
    """Activation x weight width. The value is log2 of the MACs per PE."""
    A8W4 = 0
    A4W4 = 1
    A2W2 = 2
    A1W1 = 3

    @property
    def a_bits(self):
        return 8 >> self

    @property
    def w_bits(self):
        return (4, 4, 2, 1)[self]

    @property
    def per_pe(self):
        return 1 << self


OP_UNIT = {Op.LOAD: Unit.LOAD, Op.EXEC: Unit.EXEC, Op.REQUANT: Unit.STORE, Op.STORE: Unit.STORE}

# token channel -> (flag bit in the producer, flag bit in the consumer)
POP_PREV, POP_NEXT, PUSH_PREV, PUSH_NEXT, IRQ = (1 << b for b in range(3, 8))
CHANNEL = {
    (Unit.LOAD, Unit.EXEC): (PUSH_NEXT, POP_PREV),
    (Unit.EXEC, Unit.LOAD): (PUSH_PREV, POP_NEXT),
    (Unit.EXEC, Unit.STORE): (PUSH_NEXT, POP_PREV),
    (Unit.STORE, Unit.EXEC): (PUSH_PREV, POP_NEXT),
}


def _pack(*fields):
    """fields: (value, lsb, width)"""
    word = 0
    for value, lsb, width in fields:
        value = int(value)
        assert 0 <= value < (1 << width), f"field at bit {lsb}: {value} exceeds {width} bits"
        word |= value << lsb
    return word


@dataclass
class Instr:
    unit: Unit
    word: int


class Program:
    """Instruction list with token bookkeeping.

    Instructions of different units run concurrently. `sync(a, b)` orders them:
    the next instruction of unit b waits for everything issued so far to unit a.
    """

    def __init__(self):
        self.instrs = []
        self._pending = {u: 0 for u in Unit}  # pop flags for the next instruction
        self._tokens = {ch: 0 for ch in CHANNEL}

    # ---- instructions
    def _emit(self, unit, word):
        word |= self._pending[unit]
        self._pending[unit] = 0
        self.instrs.append(Instr(unit, word))

    def nop(self, unit):
        self._emit(unit, _pack((Op.NOP, 0, 3), (unit, 8, 2)))

    def _mem(self, op, buf, local, ext, beats, mem):
        self._emit(OP_UNIT[op], _pack((op, 0, 3), (buf, 8, 2), (mem, 10, 1), (local, 16, 16),
                                      (beats, 32, 16), (ext, 64, 64)))

    def load(self, buf, local, ext, beats, mem=Mem.HOST):
        self._mem(Op.LOAD, buf, local, ext, beats, mem)

    def store(self, buf, local, ext, beats, mem=Mem.HOST):
        self._mem(Op.STORE, buf, local, ext, beats, mem)

    def exec(self, ws, prec, abuf, wbuf, acc, length, nrows=0, a_unsigned=False,
             accumulate=False, shl4=False, keep_w=False, bias=None):
        self._emit(Unit.EXEC, _pack(
            (Op.EXEC, 0, 3), (ws, 8, 1), (prec, 9, 2), (a_unsigned, 11, 1), (accumulate, 12, 1),
            (keep_w, 13, 1), (shl4, 14, 1), (abuf, 16, 16), (wbuf, 32, 16), (acc, 48, 16),
            (length, 64, 16), (nrows, 80, 16),
            (bias is not None, 15, 1), (bias or 0, 96, 16)))

    def requant(self, prec, acc, abuf, nrows, mult, shift, slot=0, unsigned=True):
        self._emit(Unit.STORE, _pack(
            (Op.REQUANT, 0, 3), (prec, 8, 2), (unsigned, 11, 1), (slot, 12, 4), (acc, 16, 16),
            (abuf, 32, 16), (nrows, 48, 16), (mult, 64, 16), (shift, 80, 6)))

    # ---- synchronisation
    def push(self, src, dst):
        """Lets the last instruction of `src` produce a token for `dst`."""
        flag = CHANNEL[src, dst][0]
        last = next((i for i in reversed(self.instrs) if i.unit == src), None)
        if last is None or last.word & flag:
            self.nop(src)
            last = self.instrs[-1]
        last.word |= flag
        self._tokens[src, dst] += 1

    def pop(self, src, dst):
        """Lets the next instruction of `dst` wait for a token from `src`."""
        flag = CHANNEL[src, dst][1]
        assert self._tokens[src, dst] > 0, "pop without a matching push would deadlock"
        if self._pending[dst] & flag:
            self.nop(dst)
        self._pending[dst] |= flag
        self._tokens[src, dst] -= 1

    def sync(self, src, dst):
        if not any(i.unit == src for i in self.instrs):
            return
        if (src, dst) in CHANNEL:
            self.push(src, dst)
            self.pop(src, dst)
        else:  # LOAD <-> STORE have no direct channel
            self.sync(src, Unit.EXEC)
            self.nop(Unit.EXEC)
            self.sync(Unit.EXEC, dst)

    def finish(self):
        """Consumes left-over tokens and raises the interrupt when all is done."""
        for (src, dst), n in list(self._tokens.items()):
            for _ in range(n):
                self.pop(src, dst)
        for unit in Unit:
            if self._pending[unit]:
                self.nop(unit)
        self.sync(Unit.LOAD, Unit.STORE)
        self.sync(Unit.EXEC, Unit.STORE)
        self.nop(Unit.STORE)
        self.instrs[-1].word |= IRQ
        return self

    def words(self):
        return [i.word for i in self.instrs]
