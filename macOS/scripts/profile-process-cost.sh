#!/bin/bash
# Aggregate task counters for explicitly named processes; no attach, stacks or privilege escalation.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -O -swift-version 6 -parse-as-library -DPROCESS_COST_COMMAND \
    Tools/Benchmarks/ProcessCost.swift -o .build/process-cost
exec .build/process-cost "$@"
