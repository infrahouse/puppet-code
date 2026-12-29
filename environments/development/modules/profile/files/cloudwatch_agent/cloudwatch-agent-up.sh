#!/usr/bin/env bash
# cloudwatch-agent-up check|apply|record: whether the CloudWatch agent runs with the config that Puppet wrote.
#
# For the hosts that may do nothing without the agent: profile::cloudwatch_agent's must_run.
#
#   check   Exits 0 if the agent was started with the config and the unit's drop-ins as they are now, and has run for a
#           few seconds. It changes nothing, and answers within 10 seconds.
#   apply   Makes it so. If the agent was started with anything else, it takes the config and is restarted. Then waits
#           until it has run for a few seconds. Exits 1 and says why if the agent refuses the config, can't be restarted
#           or doesn't stay up. Ends within 40 seconds.
#   record  The unit calls this right before it starts the agent, and it notes what the agent is started with.
#
# Puppet's own resources can't tell. Each of them acts on a change that it sees once: a config that was refused, or a
# restart that failed and left the old process, is no change to the next run. And `systemctl start` succeeds before the
# agent has read its config, because the unit is Type=simple. An agent that can't use its config ends right away, and
# systemd starts it again a minute later.
#
# This is about the host only. An agent that runs and can't send to CloudWatch is up: it tries again by itself.
set -uo pipefail
export LC_ALL=C

readonly unit=amazon-cloudwatch-agent.service
readonly config=/etc/aws/amazon-cloudwatch-agent.json
readonly drop_ins=/etc/systemd/system/amazon-cloudwatch-agent.service.d
readonly control=/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl
# The agent's own copy of the config, which it reads when it starts. fetch-config gives the copy this name only once the
# agent has validated it.
readonly taken=/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.d/file_amazon-cloudwatch-agent.json
readonly started_with=/run/cloudwatch-agent-started-with
# The agent's name as the kernel has it, cut to 15 characters. The unit first runs a program that translates the config
# and then becomes the agent, in the same process.
readonly agent=amazon-cloudwat
# How long the process of an agent that is up has run, in seconds. One that can't use its config ends sooner.
readonly settled=5
# How long the two may take, in seconds, and what may come on top to say why.
readonly check_limit=8
readonly apply_limit=30
readonly why_limit=5

# Runs a command until the deadline at most, and a second more if it ignores a SIGTERM. After the deadline it fails at
# once. All of these depend on something that may not answer, systemd above all.
ask() {
  local left=$((deadline - SECONDS))
  ((left > 0)) && timeout --kill-after=1 "$left" "$@"
}

# Whether the agent was started with what is there now, and would be again: it has taken the config, and systemd has
# read the drop-ins. Sets `pid`.
is_current() {
  local key value reload=yes
  pid=0
  while IFS='=' read -r key value; do
    case $key in
      MainPID) pid=$value ;;
      NeedDaemonReload) reload=$value ;;
    esac
  done < <(ask systemctl show "$unit" --property=MainPID,NeedDaemonReload)
  [[ $reload == no ]] && cmp --silent "$config" "$taken" &&
    cat "$config" "$drop_ins"/*.conf | cmp --silent - "$started_with"
}

# Whether the process of `pid` is the agent, and has run for a while.
is_settled() {
  local seconds name
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  read -r seconds name < <(ask ps -o etimes=,comm= -p "$pid") || return 1
  [[ $name == "$agent" ]] && ((seconds >= settled))
}

give_up() {
  echo "$1. The end of the journal of $unit:"
  deadline=$((SECONDS + why_limit))
  ask journalctl --unit="$unit" --lines=20 --output=cat --no-pager
  exit 1
}

case ${1:-} in
  check)
    deadline=$((SECONDS + check_limit))
    is_current && is_settled
    ;;
  apply)
    deadline=$((SECONDS + apply_limit))
    if ! is_current; then
      ask systemctl daemon-reload || give_up "systemd didn't read its units again"
      ask "$control" -a fetch-config -m ec2 -c "file:$config" || give_up "The agent didn't take $config"
      ask systemctl restart "$unit" || give_up "The agent didn't restart"
    fi
    until is_current && is_settled; do
      ((SECONDS < deadline)) || give_up "The agent doesn't stay up, or not with $config"
      sleep 1
    done
    ;;
  record)
    cat "$taken" "$drop_ins"/*.conf > "$started_with"
    ;;
  *)
    echo "Usage: ${0##*/} check|apply|record" >&2
    exit 2
    ;;
esac
