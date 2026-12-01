#!/usr/bin/env bash
# tools/lane/verdict.sh — placeholder; filled in by the release-lane build (plan M2/M3).
set -euo pipefail
echo "gate result: ${1:-unknown}"; [ "${1:-}" = success ]
