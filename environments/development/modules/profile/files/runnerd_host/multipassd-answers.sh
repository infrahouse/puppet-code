#!/bin/bash
# multipassd-answers.sh -- succeeds once Multipass's daemon answers and is there to stay.
#
#   multipassd-answers.sh <seconds to wait at most; 0 asks once>
#
# multipassd restarts by itself right after the snap's install, and may answer before that. So an answer counts only
# from a daemon that has run for a while.
#
# Puppet runs this from the module, as a step of profile::runnerd_host::slots and as that step's guard. What it says is
# ASCII: see run-step.sh.
set -uo pipefail

wait_seconds=$1

readonly SETTLED_SECONDS=20
readonly POLL_SECONDS=3

export HOME=/root LC_ALL=C.UTF-8

# Succeeds, or leaves in $why what is missing.
settled_and_answers() {
  local started uptime
  started=$(/usr/bin/systemctl show --property=ActiveEnterTimestampMonotonic --value \
    snap.multipass.multipassd.service 2>&1) || {
    why=$started
    return 1
  }
  read -r uptime _ < /proc/uptime
  # Both count from the boot: systemd in microseconds, the kernel in seconds. A step of the clock changes neither.
  if ((${uptime%.*} - started / 1000000 < SETTLED_SECONDS)); then
    why="it started less than $SETTLED_SECONDS s ago"
    return 1
  fi
  why=$(/usr/bin/timeout 30 /snap/bin/multipass list 2>&1)
}

until settled_and_answers; do
  if ((SECONDS >= wait_seconds)); then
    printf '%s\n' "multipassd doesn't answer after $SECONDS s: $why" | /usr/bin/tr -c '\n\t -~' '?' >&2
    exit 1
  fi
  /usr/bin/sleep "$POLL_SECONDS"
done
