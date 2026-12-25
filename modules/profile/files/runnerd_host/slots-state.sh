#!/bin/bash
# slots-state.sh -- looks for this runnerd host's slots: runnerd's VMs, each with the snapshot that runnerd restores
# before a job.
#
#   slots-state.sh origin <the slots' host name> <number of slots> <the slot image's file>
#   slots-state.sh may-start <the slots' host name> <number of slots> <the marker of a terminating host>
#
# origin: where the host has its slots from. It prints one word, and no line feed:
#
#   missing  The host has to make its slots.
#   made     It has made them, from the slot image, whose file is there.
#   shipped  They came with the image the host booted: there is no such file.
#
# On a host where runnerd has started, it is one of the last two, whatever became of the slots: they are runnerd's from
# then on, and nothing makes them again. Puppet enables runnerd's unit when it first starts it, and never before.
#
# may-start: whether Puppet may go on to runnerd's service, which it starts unless the unit is active. It exits 0 if:
#
#   - the marker says that the host is terminating: systemd then skips every start, see profile::runnerd_host::drain;
#   - runnerd is up: there is nothing to start;
#   - every slot is there with its snapshot.
#
# Otherwise it says which slots the host lacks, or that runnerd is stopping. A start that comes during a stop waits in
# systemd until the stop has ended, which takes as long as runnerd's longest job, and nobody looks at the slots then.
#
# Puppet runs this from the module: `origin` while it compiles the catalog, when a new host has nothing of its own yet,
# and again as the guard of the slots' build; `may-start` right before runnerd's start. It changes nothing. When it
# can't tell, it says why and exits 1: a wrong "missing" would build slots on a host that has them. What it says is
# ASCII: see run-step.sh.
set -uo pipefail

question=$1
slot_host=$2
slots=$3

# How long Multipass may take to answer: just after a boot, or after its own install, it doesn't at once.
readonly ANSWER_SECONDS=120
readonly POLL_SECONDS=5

# Puppet takes HOME from what it runs, and the Multipass snap's client keeps files of its own there.
export HOME=/root LC_ALL=C.UTF-8

fail() {
  printf '%s\n' "$*" | /usr/bin/tr -c '\n\t -~' '?' >&2
  exit 1
}

# runnerd's unit, in $unit. Of a unit that isn't installed, systemctl says that it is inactive, with no unit file
# state, and exits 0.
look_at_runnerd() {
  unit=$(/usr/bin/systemctl show --property=ActiveState --property=UnitFileState runnerd.service 2>&1) ||
    fail "can't tell whether runnerd has started: systemctl show runnerd.service: $unit"
}

# The slots that the host lacks, or whose snapshot it lacks, in $lacking.
look_for_slots() {
  local listing='' number
  lacking=()
  if [[ -x /snap/bin/multipass ]]; then
    until listing=$(/usr/bin/timeout 30 /snap/bin/multipass list --snapshots --format csv 2>&1); do
      ((SECONDS < ANSWER_SECONDS)) ||
        fail "can't tell whether this host has its slots: multipass list --snapshots fails for $SECONDS s: $listing"
      /usr/bin/sleep "$POLL_SECONDS"
    done
  fi
  for ((number = 1; number <= slots; number++)); do
    [[ $'\n'"$listing" == *$'\n'"$slot_host-$number,clean,"* ]] || lacking+=("$slot_host-$number")
  done
}

origin() { # origin <the slot image's file>
  look_at_runnerd
  if [[ "$unit" != *UnitFileState=enabled* && "$unit" == *ActiveState=inactive* ]]; then
    look_for_slots
    if ((${#lacking[@]})); then
      printf 'missing'
      return
    fi
  fi
  if [[ -e "$1" ]]; then printf 'made'; else printf 'shipped'; fi
}

may_start() { # may_start <the marker of a terminating host>
  [[ ! -e "$1" ]] || return 0
  look_at_runnerd
  case "$unit" in
    *ActiveState=active*) return 0 ;;
    *ActiveState=deactivating*) fail "runnerd must not start: it is stopping. A run after that looks for its slots" ;;
  esac
  look_for_slots
  ((${#lacking[@]} == 0)) || fail "runnerd must not start: this host lacks ${lacking[*]}, or its snapshot 'clean'"
}

case "$question" in
  origin) origin "$4" ;;
  may-start) may_start "$4" ;;
  *) fail "slots-state.sh: no such question: $question" ;;
esac
