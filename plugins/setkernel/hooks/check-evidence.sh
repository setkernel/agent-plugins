#!/bin/sh
# check-evidence: keep a run that changed files from finishing before a check passed (setkernel/hq#2678).
#   sh check-evidence.sh    Stop: block unless a check command ran and passed after the last edit.
# Off unless SETKERNEL_CHECK_EVIDENCE names a file for the count of blocks: hq's assign.yml sets it
# for issue and changes runs. Unlike verify-gate.sh it runs none of the repo's code: a hook runs
# outside the sandbox, so it only reads the transcript for the check the run made inside it.
# Fails open: no node, or anything unexpected, lets the run stop.
[ -n "${SETKERNEL_CHECK_EVIDENCE:-}" ] || exit 0
# SETKERNEL_CHECK_NODE: the node to run it with (hq passes the one its run uses); else node on PATH.
node=${SETKERNEL_CHECK_NODE:-node}
command -v "$node" >/dev/null 2>&1 || exit 0
exec "$node" "$(dirname "$0")/check-evidence.mjs" "$SETKERNEL_CHECK_EVIDENCE"
