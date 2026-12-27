#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="${TMPDIR:-/tmp}/hikatube-core-smoke-$$"
trap 'rm -f "$output"' EXIT
swiftc HikaTubeCore/*.swift scripts/CoreSmokeTests.swift -o "$output"
"$output"
