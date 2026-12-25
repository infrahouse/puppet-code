#!/bin/bash
# slots-state.sh -- says whether this runnerd host has its slots: runnerd's VMs, each with the snapshot that runnerd
# restores after a job.
#
#   slots-state.sh <the slots' host name> <number of slots> <the slot image's file>
#
# It prints one word, and no line feed:
#
#   missing  The host has to make its slots.
#   made     It has made them, from the slot image, whose file is there.
#   shipped  It has them, and no such file: they came with the image the host booted.
#
# On a host where runnerd has started, the slots are never missing: they are runnerd's from then on, and one that it is
# resetting has no snapshot to show. Puppet enables runnerd's unit when it first starts it, and never before.
#
# Puppet runs this from the module: while it compiles the catalog, when a new host has nothing of its own yet, and
# again as the guard of the slots' build. It changes nothing. When it can't tell, it says why and exits 1: a wrong
# "missing" would build slots on a host that has them. What it says is ASCII: see run-step.sh.
set -uo pipefail

slot_host=$1
slots=$2
image_file=$3

# How long Multipass may take to answer: just after a boot, or after its own install, it doesn't at once.
readonly ANSWER_SECONDS=120
readonly POLL_SECONDS=5

# Puppet takes HOME from what it runs, and the Multipass snap's client keeps files of its own there.
export HOME=/root LC_ALL=C.UTF-8

fail() {
  printf '%s\n' "can't tell whether this host has its slots: $*" | /usr/bin/tr -c '\n\t -~' '?' >&2
  exit 1
}

# Of a unit that isn't installed, systemctl says that it is inactive, with no unit file state, and exits 0.
runnerd_has_started() {
  local unit
  unit=$(/usr/bin/systemctl show --property=ActiveState --property=UnitFileState runnerd.service 2>&1) ||
    fail "systemctl show runnerd.service: $unit"
  [[ "$unit" == *UnitFileState=enabled* || "$unit" != *ActiveState=inactive* ]]
}

every_slot_has_its_snapshot() {
  local listing number
  [[ -x /snap/bin/multipass ]] || return 1
  until listing=$(/usr/bin/timeout 30 /snap/bin/multipass list --snapshots --format csv 2>&1); do
    ((SECONDS < ANSWER_SECONDS)) || fail "multipass list --snapshots fails for $SECONDS s: $listing"
    /usr/bin/sleep "$POLL_SECONDS"
  done
  for ((number = 1; number <= slots; number++)); do
    [[ $'\n'"$listing" == *$'\n'"$slot_host-$number,clean,"* ]] || return 1
  done
}

if ! runnerd_has_started && ! every_slot_has_its_snapshot; then
  printf 'missing'
elif [[ -e "$image_file" ]]; then
  printf 'made'
else
  printf 'shipped'
fi
