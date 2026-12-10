#!/usr/bin/env bash
set -euo pipefail

IMAGE="synaptica-tlc:local"
TLA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ALL_SPECS=(
  "MvccSnapshotIsolation"
  "TwoPhaseCommit"
  "RaftStorageCrash"
  "PartitionRebalance"
)

REBUILD=0
SPEC="all"
for arg in "$@"; do
  case "$arg" in
    --rebuild) REBUILD=1 ;;
    *) SPEC="$arg" ;;
  esac
done

if [[ "$REBUILD" -eq 1 ]] || ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "Building $IMAGE ..."
  docker build -t "$IMAGE" "$TLA_DIR"
fi

if [[ "$SPEC" == "all" ]]; then
  TARGETS=("${ALL_SPECS[@]}")
else
  TARGETS=("$SPEC")
fi

for name in "${TARGETS[@]}"; do
  if [[ ! -f "${TLA_DIR}/${name}.cfg" ]]; then
    echo "Config not found: ${TLA_DIR}/${name}.cfg" >&2
    exit 1
  fi
  echo ""
  echo "=== Model checking ${name} ==="
  docker run --rm -v "${TLA_DIR}:/specs:ro" "$IMAGE" -workers auto -config "${name}.cfg" "${name}.tla"
done

echo ""
echo "All requested TLA+ checks passed."
