# What the stand-ins share. The host's world is /world:
#
#   actions    what was done to the host, a line per call, in order
#   questions  what was only asked
#   fail       extended regular expressions: a call that matches one fails, and says so
#   vms/       Multipass's VMs: a directory each, with a file "clean" once the VM has that snapshot
fails() { # fails <call>
  if [ -s /world/fail ] && grep -qE -f /world/fail <<< "$1"; then
    echo "stand-in: $1: made to fail" >&2
    return 0
  fi
  return 1
}

action() { # action <call>
  echo "$1" >> /world/actions
  ! fails "$1" || exit 1
}

question() { # question <call>
  echo "$1" >> /world/questions
  ! fails "$1" || exit 1
}
