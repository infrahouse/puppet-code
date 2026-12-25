# shellcheck shell=bash
# slots.sh -- how slots-state.sh and start-runnerd.sh look at a runnerd host. Both source it from the module.
#
# Each has a complain() of its own, which says what is wrong, in ASCII (see run-step.sh), and exits.

# How long Multipass may take to answer: just after a boot, or after its own install, it doesn't at once.
readonly ANSWER_SECONDS=120
readonly POLL_SECONDS=5

# Puppet takes HOME from what it runs, and the Multipass snap's client keeps files of its own there.
export HOME=/root LC_ALL=C.UTF-8

in_ascii() {
  printf '%s\n' "$*" | /usr/bin/tr -c '\n\t -~' '?'
}

# runnerd's unit, in $unit: a line for its state, and one for whether it is enabled. Of a unit that isn't installed,
# systemctl says that it is inactive, with no unit file state, and exits 0.
look_at_runnerd() {
  unit=$(/usr/bin/systemctl show --property=ActiveState --property=UnitFileState runnerd.service 2>&1) ||
    complain "can't tell whether runnerd has started: systemctl show runnerd.service: $unit"
}

# The slots that the host lacks, or whose snapshot it lacks, in $lacking. The snapshot is the one that runnerd restores
# before a job.
look_for_slots() { # look_for_slots <the slots' host name> <number of slots>
  local slot_host=$1 slots=$2 listing='' number
  lacking=()
  if [[ -x /snap/bin/multipass ]]; then
    until listing=$(/usr/bin/timeout 30 /snap/bin/multipass list --snapshots --format csv 2>&1); do
      ((SECONDS < ANSWER_SECONDS)) ||
        complain "can't tell whether this host has its slots: multipass list --snapshots fails for $SECONDS s: $listing"
      /usr/bin/sleep "$POLL_SECONDS"
    done
  fi
  for ((number = 1; number <= slots; number++)); do
    [[ $'\n'"$listing" == *$'\n'"$slot_host-$number,clean,"* ]] || lacking+=("$slot_host-$number")
  done
}
