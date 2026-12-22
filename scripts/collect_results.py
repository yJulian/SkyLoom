#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Collects measured numbers for the README: simulation counters from the last
`make system` run and sign-off metrics of the hardened macros."""
import json
import pathlib
import re

ROOT = pathlib.Path(__file__).parent.parent
OUT = ROOT / "docs/results"

sim = {"BENCH": [], "RESULT": []}
for log in sorted((ROOT / "sim_build/logs").glob("*.log")):
    for tag, data in re.findall(r"(BENCH|RESULT) (\{.*\})", log.read_text()):
        sim[tag].append({"run": log.stem, **json.loads(data)})
if sim["BENCH"]:
    (OUT / "simulation.json").write_text(json.dumps(
        {"throughput": sim["BENCH"], "inference": sim["RESULT"]}, indent=1) + "\n")

KEEP = re.compile(r"^(design__(die__bbox|instance__(area|count)|instance__utilization|lvs_error__count|"
                  r"max_(slew|cap|fanout)_violation__count)|timing__(setup|hold)__(ws|wns)(__corner:.*)?|"
                  r"power__(total|internal__total|switching__total|leakage__total)|"
                  r"(magic|klayout|route)__drc_errors?(__count)?|"
                  r"antenna__violating__(nets|pins)|route__wirelength|design__lvs_error__count|"
                  r"design__xor_difference__count)$")
for name, run in (("pe_tile", "signoff"), ("array", "signoff")):
    metrics = ROOT / "flow" / name / "runs" / run / "final/metrics.json"
    if metrics.exists():
        m = json.loads(metrics.read_text())
        (OUT / f"{name}.json").write_text(json.dumps({k: v for k, v in m.items() if KEEP.match(k)}, indent=1) + "\n")
