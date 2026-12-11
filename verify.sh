#!/bin/sh
# One-command engineering verification for the cross-platform transfer
# controller: compile RTL + self-checking scenarios, run all seven scenarios,
# replay the shipped fixture traces, synthesize the product top with Yosys
# (latch assertion + netlist JSON), and write build/VERIFY_REPORT.md.
#
# Usage: sh verify.sh [--skip-synth]
set -eu
cd "$(dirname "$0")"
mkdir -p build/sim
exec python3 -I tools/run_verify.py "$@"
