# What the stand-ins share. The host's world is /world:
#
#   actions    what was done to the host, a line per call, in order
#   questions  what was only asked
#   fail       extended regular expressions: a call that matches one fails, and says so
#   commits    runnerd's commits, oldest first: what a clone gets
#   after-*    a script that a test has run at that point, once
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

happens() { # happens <when>: runs the script /world/<when> once, if a test has put one there
  [ ! -e "/world/$1" ] || { mv "/world/$1" "/world/$1.ran" && bash "/world/$1.ran" >&2; }
}

question() { # question <call>
  echo "$1" >> /world/questions
  ! fails "$1" || exit 1
}
