# SPDX-License-Identifier: Apache-2.0
PY   ?= .venv/bin/python
N    ?= 4
HOST ?= axi          # axi | pcie
PDK_ROOT ?= $(HOME)/.ciel

.PHONY: help venv lint test unit integration system generate models area tile array clean
help:            ## Show this list
	@grep -E '^[a-z]+: .*##' $(MAKEFILE_LIST) | sed 's/:.*##/\t/' | expand -t 14
venv:            ## Create the python environment
	uv venv --python 3.12 .venv && uv pip install --python .venv/bin/python -r requirements.txt
lint:            ## Verilator lint of the top level selected by HOST
	verilator --lint-only -Wall rtl/lint.vlt -f rtl/files.f --top-module pengine_$(strip $(HOST))_top
test: unit integration system  ## Run all tests
unit integration system:       ## Run one group of tests (N = parallel jobs)
	$(PY) -m pytest tb/run.py -k test_$@ -n $(N)
generate:        ## Regenerate top levels, simulation wrappers and diagrams
	python3 scripts/gen_tops.py && python3 scripts/draw.py
models:          ## Retrain the demo networks
	$(PY) models/train_digits.py
area:            ## Logic synthesis area of 8x8, 16x16 and 32x32
	PDK_ROOT=$(PDK_ROOT) python3 flow/synth/area.py
tile:            ## Harden the PE tile: RTL -> GDS with LibreLane
	cd flow/pe_tile && librelane --pdk-root $(PDK_ROOT) --pdk sky130A --run-tag signoff --overwrite config.yaml
array:           ## Assemble the 32x32 array from hardened tiles (after `make tile`)
	python3 flow/array/gen_config.py 32 32
	cd flow/array && librelane --pdk-root $(PDK_ROOT) --pdk sky130A --run-tag signoff --overwrite \
	  --skip Odb.CheckDesignAntennaProperties config.json
clean:           ## Remove simulation output
	rm -rf sim_build .pytest_cache
