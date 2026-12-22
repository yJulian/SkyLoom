#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Quantisation aware training of small MLPs on the 8x8 digits data set
(scikit-learn, 1797 images). Exports integer weights, biases and requantisation
constants that run bit exactly on PEngine.

    python models/train_digits.py     ->  models/digits_{a4w4,a2w2}.npz
"""
import pathlib
import sys

import numpy as np
from sklearn.datasets import load_digits
from sklearn.model_selection import train_test_split

ROOT = pathlib.Path(__file__).parent
sys.path.insert(0, str(ROOT.parent / "sw"))
from pengine import Layer, Prec                      # noqa: E402
from pengine.driver import reference                 # noqa: E402

SHIFT = 16


def quantise(w, bits):
    top = (1 << (bits - 1)) - 1
    # two bit weights are ternary; their threshold follows the mean magnitude
    scale = np.abs(w).max() / top if bits > 2 else 1.5 * np.abs(w).mean() + 1e-9
    return np.clip(np.rint(w / scale), -top, top), scale


def train(prec, hidden, epochs, seed=0):
    r = np.random.default_rng(seed)
    x, y = load_digits(return_X_y=True)
    amax = (1 << prec.a_bits) - 1
    xq = np.minimum(np.rint(x * amax / 16), amax)
    xtr, xte, ytr, yte = train_test_split(xq, y, test_size=0.25, random_state=0, stratify=y)
    sizes = [64, *hidden, 10]
    ws = [r.normal(0, 1 / np.sqrt(a), (a, b)) for a, b in zip(sizes, sizes[1:])]
    bs = [np.zeros(b) for b in sizes[1:]]
    alpha = [None] * len(hidden)     # activation step sizes, tracked as running mean
    params = ws + bs
    m1, m2 = [np.zeros_like(p) for p in params], [np.zeros_like(p) for p in params]
    step = 0
    for ep in range(epochs):
        lr = 3e-3 * 0.5 * (1 + np.cos(np.pi * ep / epochs))
        for idx in np.array_split(r.permutation(len(xtr)), len(xtr) // 32):
            h, cache = xtr[idx] / amax, []
            for i, (w, b) in enumerate(zip(ws, bs)):
                q, s = quantise(w, prec.w_bits)
                z = h @ (q * s) + b
                if i == len(ws) - 1:
                    cache.append((h, None))
                    break
                peak = np.percentile(z, 99) / amax
                alpha[i] = peak if alpha[i] is None else 0.98 * alpha[i] + 0.02 * peak
                u = z / alpha[i]
                cache.append((h, (u > 0) & (u < amax)))
                h = np.clip(np.floor(u + 0.5), 0, amax) * alpha[i]
            p = np.exp(z - z.max(1, keepdims=True))
            p /= p.sum(1, keepdims=True)
            p[np.arange(len(idx)), ytr[idx]] -= 1
            g, gw, gb = p / len(idx), [], []
            for i in reversed(range(len(ws))):   # straight-through estimator
                h, mask = cache[i]
                if mask is not None:
                    g = g * mask
                gw.insert(0, h.T @ g)
                gb.insert(0, g.sum(0))
                g = g @ (quantise(ws[i], prec.w_bits)[0] * quantise(ws[i], prec.w_bits)[1]).T
            step += 1
            for j, (q, d) in enumerate(zip(params, gw + gb)):
                m1[j] = 0.9 * m1[j] + 0.1 * d
                m2[j] = 0.999 * m2[j] + 0.001 * d * d
                q -= lr * (m1[j] / (1 - 0.9**step)) / (np.sqrt(m2[j] / (1 - 0.999**step)) + 1e-8)

    layers, s_in = [], 1 / amax
    for i, (w, b) in enumerate(zip(ws, bs)):
        q, s = quantise(w, prec.w_bits)
        last = i == len(ws) - 1
        mult = 1 if last else int(round(s_in * s / alpha[i] * (1 << SHIFT)))
        layers.append(Layer(q.astype(np.int8), np.rint(b / (s_in * s)).astype(np.int32), prec, mult,
                            0 if last else SHIFT, None if last else prec, f"fc{i}"))
        if not last:
            assert 0 < mult < 65536
            s_in = alpha[i]
    acc = (reference(xte, layers).argmax(1) == yte).mean()
    return layers, xte.astype(np.uint8), yte, acc


def save(path, layers, x, y):
    arrays = dict(x=x, y=y.astype(np.uint8), prec=int(layers[0].prec), n=len(layers))
    for i, l in enumerate(layers):
        arrays |= {f"w{i}": l.w, f"b{i}": l.b, f"q{i}": np.array([l.mult, l.shift])}
    np.savez_compressed(path, **arrays)


def load(path):
    d = np.load(path)
    n, prec = int(d["n"]), Prec(int(d["prec"]))
    layers = [Layer(d[f"w{i}"], d[f"b{i}"], prec, *map(int, d[f"q{i}"]),
                    out_prec=prec if i < n - 1 else None, name=f"fc{i}") for i in range(n)]
    return layers, d["x"].astype(np.int64), d["y"]


if __name__ == "__main__":
    for prec, hidden, epochs in ((Prec.A4W4, [64], 40), (Prec.A2W2, [128, 128], 60)):
        layers, x, y, acc = train(prec, hidden, epochs)
        save(ROOT / f"digits_{prec.name.lower()}.npz", layers, x, y)
        print(f"{prec.name}: 64-{'-'.join(map(str, hidden))}-10, test accuracy {acc:.2%} "
              f"({len(y)} images)")
