#!/bin/bash
# run-step.sh -- runs the command of one step of profile::runnerd_host::slots, for Puppet's log to have what it printed.
#
#   run-step.sh <seconds> <command> [<argument>...]
#
# It ends the command after that many seconds, and says so: of a command that Puppet itself ends, the log has nothing.
#
# The command gets the locale that a root shell has on Ubuntu. Without it, each of Multipass's commands prints a
# warning about the locale.
#
# Of each line, it prints what a terminal would end up showing. Multipass draws a spinner and counts percentages, also
# into a pipe, and the reason of a failure comes at the end of that line.
#
# And it prints ASCII alone, with a ? for any other byte. ih-puppet runs Puppet without a locale. Puppet then fails a
# step that prints another byte ("invalid byte sequence in US-ASCII"), and hides what it printed, even if the command
# succeeded.
set -uo pipefail

seconds=$1
shift

# In a line: "erase the line" goes back to its start, as a carriage return does; the cursor's other codes go; so does a
# character with a backspace after it; and of what is left, the last thing written from the line's start stays.
readonly AS_SHOWN='s/\x1b\[2K/\r/g; s/\x1b\[[0-9;]*[A-Za-z]//g; s/.\x08//g; s/\r+$//; s/.*\r//'

LC_ALL=C.UTF-8 /usr/bin/timeout --kill-after=30 "$seconds" "$@" 2>&1 < /dev/null |
  LC_ALL=C /usr/bin/sed --regexp-extended "$AS_SHOWN" |
  LC_ALL=C /usr/bin/tr -c '\n\t -~' '?'
status=${PIPESTATUS[0]}
# timeout(1)'s codes: the command ended on its SIGTERM, or had to be killed. Of a command that something else killed,
# the time isn't over.
if ((SECONDS >= seconds && (status == 124 || status == 137))); then
  echo "run-step.sh: ended after $seconds s: $*"
fi
exit "$status"
