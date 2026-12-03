#!/usr/bin/env bash
# Runs the bench command given, writes the medians it printed to the job summary, and turns a failure into a warning
# annotation as well as a failed exit. A passing run prints only the status line's median; a missed budget prints the
# median in its failure message.
#
# usage: bench.sh <platform> <command>...
set -euo pipefail

if [ $# -lt 2 ]; then
  echo "usage: $0 <platform> <command>..." >&2
  exit 2
fi
platform=$1
shift

log=$(mktemp)
trap 'rm -f "$log"' EXIT
if "$@" 2>&1 | tee "$log"; then
  result=passed
else
  result=failed
fi

{
  echo "### Bench on $platform: $result"
  echo
  echo '```'
  grep -E 'median|Expectation failed' "$log" || echo '(no median printed)'
  echo '```'
} >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"

if [ "$result" = failed ]; then
  echo "::warning::bench failed on $platform"
  exit 1
fi
