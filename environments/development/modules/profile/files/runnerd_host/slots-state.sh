#!/bin/bash
# slots-state.sh -- says where this runnerd host has its slots from: runnerd's VMs, each with the snapshot that runnerd
# restores before a job.
#
#   slots-state.sh <the slots' host name> <number of slots> <the slot image's file>
#
# It prints one word, and no line feed:
#
#   missing  The host has to make its slots.
#   made     It has made them, from the slot image, whose file is there.
#   shipped  They came with the image the host booted: there is no such file.
#
# On a host where runnerd has started, it is one of the last two, whatever became of the slots: they are runnerd's from
# then on, and nothing makes them again. Puppet enables runnerd's unit once it has first started it, and never before.
#
# Puppet runs this from the module: while it compiles the catalog, when a new host has nothing of its own yet, and
# again as the guard of the slots' build. It changes nothing. When it can't tell, it says why and exits 1: a wrong
# "missing" would build slots on a host that has them.
set -uo pipefail

# shellcheck source=slots.sh
. "${BASH_SOURCE[0]%/*}/slots.sh"

complain() {
  in_ascii "$*" >&2
  exit 1
}

look_at_runnerd
if [[ "$unit" != *UnitFileState=enabled* && "$unit" == *ActiveState=inactive* ]]; then
  look_for_slots "$1" "$2"
  if ((${#lacking[@]})); then
    printf 'missing'
    exit
  fi
fi
if [[ -e "$3" ]]; then printf 'made'; else printf 'shipped'; fi
