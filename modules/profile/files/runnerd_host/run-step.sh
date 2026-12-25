#!/bin/bash
# run-step.sh -- runs the command of one step of profile::runnerd_host::slots, for Puppet's log to have what it printed.
#
#   run-step.sh <seconds> <command> [<argument>...]
#
# It ends the command after that many seconds, and says so: of a command that Puppet itself ends, the log has nothing.
#
# And it prints ASCII alone, with a ? for any other byte. ih-puppet runs Puppet without a locale. Puppet then fails a
# step that prints another byte ("invalid byte sequence in US-ASCII"), and hides what it printed, even if the command
# succeeded.
set -uo pipefail

seconds=$1
shift

/usr/bin/timeout --kill-after=30 "$seconds" "$@" 2>&1 < /dev/null | LC_ALL=C /usr/bin/tr -c '\n\t -~' '?'
status=${PIPESTATUS[0]}
# timeout(1)'s codes: the command ended on its SIGTERM, or had to be killed. Of a command that something else killed,
# the time isn't over.
if ((SECONDS >= seconds && (status == 124 || status == 137))); then
  echo "run-step.sh: ended after $seconds s: $*"
fi
exit "$status"
