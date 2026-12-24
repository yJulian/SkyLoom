#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Removes the antenna violations of a routed chip in rounds:
# check -> ECO diodes -> detailed routing. Run it inside the LibreLane shell.
#
#   antenna_rounds.sh <resolved.json> <state_out.json of the routing> <out dir> [rounds]
#
# Round 1 also inserts the delay cells of eco_hold_8x8.json. They were chosen for one
# particular layout: check hold and update the list after a change. All rounds but the last
# stop routing after 14 iterations, because the next round routes again anyway.
set -euo pipefail
config=$(realpath "$1"); state=$(realpath "$2"); mkdir -p "$3"; out=$(realpath "$3"); rounds=${4:-4}
cd "$(dirname "$0")"

antennas() {  # <state> <prefix>
    ODB=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['odb'])" "$1") \
        REPORT=$2.rpt PINS=$2.pins openroad -exit -no_splash antenna_pins.tcl | grep ANT-000
}
step() {  # <id> <name>: runs on $state and advances it
    python3 -m librelane.steps run --id "$1" -c "$out/r$r.json" -i "$state" -o "$out/$2_r$r" \
        --pdk-root "${PDK_ROOT:-$HOME/.ciel}" > "$out/$2_r$r.log" 2>&1
    state=$out/$2_r$r/state_out.json
}

for r in $(seq "$rounds"); do
    antennas "$state" "$out/ant_r$r"
    python3 eco_diodes.py "$out/ant_r$r.rpt" "$out/ant_r$r.pins" "$out/diodes_r$r.json"
    python3 - "$config" "$out" "$r" "$([ "$r" = "$rounds" ] && echo 64 || echo 14)" <<'PY'
import json, sys
config, out, r, iterations = sys.argv[1:]
c = json.load(open(config))
c["DRT_OPT_ITERS"] = int(iterations)
c["INSERT_ECO_BUFFERS"] = json.load(open("eco_hold_8x8.json"))
c["INSERT_ECO_DIODES"] = json.load(open(f"{out}/diodes_r{r}.json"))
json.dump(c, open(f"{out}/r{r}.json", "w"), indent=1)
PY
    if [ "$r" = 1 ]; then step Odb.InsertECOBuffers buffers; fi
    step Odb.InsertECODiodes diodes
    step OpenROAD.DetailedRouting route
    echo "round $r: $(grep '100%' "$out/route_r$r.log" | tail -1 | awk '{print $(NF-1)}') routing violations"
done
antennas "$state" "$out/ant_final"
echo "result: $state"
