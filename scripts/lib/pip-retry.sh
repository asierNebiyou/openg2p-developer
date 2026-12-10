#!/usr/bin/env bash
# Transparent retry wrapper around pip.
#
# WHY
# ---
# Many of these projects pin dependencies to GitHub directly
# (git+https://github.com/...@tag). pip's own --retries covers only its index
# HTTP requests, NOT git clones, so a single reset connection aborts an install
# that is otherwise minutes from finishing:
#
#   error: RPC failed; curl 56 Recv failure: Connection reset by peer
#   fatal: early EOF / fatal: index-pack failed
#   make: *** [install-pbms-bg-tasks] Error 1
#
# Seen three runs in a row here, in two different install steps, on clones that
# do succeed when retried (measured 54s and 125s for the same repo) — the
# network is simply slow enough to drop them. Without a retry a developer
# following the setup manual just sees setup die at a random step.
#
# HOW
# ---
# Defining a shell function named `pip` shadows the venv's pip for every call in
# the sourcing script, so no call site needs changing. `command pip` reaches the
# real binary, which is what the function itself invokes — so this cannot
# recurse.
#
# Only network-ish failures are worth retrying, but pip does not give a
# distinguishable exit code for them, so this retries any failure. That is safe:
# a genuinely broken install fails all three times and still reports its own
# error, just ~15s later.
pip() {
  local attempt rc
  for attempt in 1 2 3; do
    rc=0
    command pip "$@" || rc=$?
    if (( rc == 0 )); then
      return 0
    fi
    if (( attempt < 3 )); then
      echo "[pip-retry] pip failed (attempt ${attempt}/3, exit ${rc}) — retrying in $((attempt * 5))s: $*" >&2
      sleep $((attempt * 5))
    fi
  done
  echo "[pip-retry] pip still failing after 3 attempts: $*" >&2
  return "$rc"
}
