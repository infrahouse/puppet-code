#!/bin/bash
# start-runnerd.sh -- starts runnerd, if this host has all its slots.
#
#   start-runnerd.sh <the slots' host name> <number of slots> <the marker of a terminating host>
#
# Nothing else that Puppet does starts runnerd. The look for the slots and the start are one step, and nothing that this
# script or Puppet saw earlier lets runnerd start:
#
#   - a runnerd that is up needs no start, and gets none here, whatever becomes of it a moment later;
#   - while runnerd stops, there is no start. One that systemd accepts during a stop waits until the stop has ended,
#     which takes as long as runnerd's longest job, and nobody looks for the slots then;
#   - a stop may begin while this script looks for the slots. --job-mode=fail has systemd itself refuse the start then.
#
# If it doesn't start runnerd, it says why and exits 1. On a terminating host that is no error, and the group may end
# the host at any moment here: the drain makes the marker first, and then stops runnerd (see
# profile::runnerd_host::drain).
#
# Puppet runs this from the module, as a step of profile::runnerd_host.
set -uo pipefail

terminating=$3

# shellcheck source=slots.sh
. "${BASH_SOURCE[0]%/*}/slots.sh"

complain() {
  [[ ! -e "$terminating" ]] || exit 0
  in_ascii "runnerd isn't started: $*" >&2
  exit 1
}

look_at_runnerd
case "$unit" in
  *ActiveState=active*) exit 0 ;;
  *ActiveState=deactivating*) complain "it is stopping. A run after that looks for its slots" ;;
esac

look_for_slots "$1" "$2"
((${#lacking[@]} == 0)) || complain "this host lacks ${lacking[*]}, or its snapshot 'clean'"

# Puppet's own start takes a mask off first.
said=$(/usr/bin/systemctl unmask runnerd.service 2>&1 &&
  /usr/bin/systemctl start --job-mode=fail runnerd.service 2>&1) || complain "$said"
