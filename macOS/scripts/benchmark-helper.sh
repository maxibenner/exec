#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
minimum_macos="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"
MACOSX_DEPLOYMENT_TARGET="$minimum_macos" CARGO_TARGET_DIR="$PWD/.build/backend" CARGO_PROFILE_RELEASE_STRIP=none \
    "${CARGO:-cargo}" build --manifest-path ../backend/Cargo.toml --locked --release --bin exec-agent
source ./scripts/shared-transcript.sh
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(
    find Sources/Exec ../shared/ExecRemote/Sources/ExecRemote -name '*.swift' \
        ! -name ExecApp.swift ! -name ChatView.swift ! -name SparkleUpdater.swift | sort
)
swiftc -O -swift-version 6 -parse-as-library "${exec_transcript_flags[@]}" "${sources[@]}" \
    Tools/Benchmarks/{ProcessCost,HelperCostBenchmark}.swift -o .build/helper-cost
copy_exec_transcript_resources .build
exec .build/helper-cost "$@"
