#!/usr/bin/env bash
# Single entrypoint, dispatching on the first argument.
#
# Step Functions' ECS integration accepts Command in a container
# override but NOT EntryPoint -- it rejects the definition outright at
# deploy time with SCHEMA_VALIDATION_FAILED. One image has to serve four
# stages, so the stage comes in as an argument instead.
#
# This also removes a real footgun. With ENTRYPOINT run.sh, a Command
# override does not replace the entrypoint, it appends ARGUMENTS to it:
# passing ["/opt/dip/swap.sh"] once ran `run.sh /opt/dip/swap.sh` and
# started an 84-minute rebuild where a 20-second script was intended.
# Here an unrecognised first argument is an error, not a silent full
# rebuild.
set -euo pipefail

cmd="${1:-rebuild}"
shift 2>/dev/null || true

case "$cmd" in
  rebuild)   exec /opt/dip/run.sh "$@" ;;
  provision) exec /opt/dip/provision-build-instance.sh "$@" ;;
  promote)   exec /opt/dip/promote-instance.sh "$@" ;;
  cleanup)   exec /opt/dip/cleanup-build-instance.sh "$@" ;;
  swap)      exec /opt/dip/swap.sh "$@" ;;
  shell)     exec /bin/bash "$@" ;;
  *)
    echo "unknown stage: '${cmd}'" >&2
    echo "expected one of: rebuild provision promote cleanup swap shell" >&2
    exit 2 ;;
esac
