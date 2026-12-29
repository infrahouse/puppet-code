#!/usr/bin/env bash
# cloudwatch-agent-up [<seconds>]: whether the CloudWatch agent runs, and stays up.
#
# Exits 0 as soon as the agent has run for a few seconds, and 1 if it hasn't within <seconds>, by default at once. Then
# it prints the end of the unit's journal, which says why.
#
# `systemctl start` can't tell. The unit is Type=simple, so a start succeeds before the agent has read its config. An
# agent that can't use its config ends right away, and systemd starts it again a minute later.
#
# This is about the host only. An agent that runs and can't send to CloudWatch is up: it tries again by itself.
set -uo pipefail

readonly unit=amazon-cloudwatch-agent.service
# The agent's name as the kernel has it, cut to 15 characters. The unit first runs a program that translates the config
# and then becomes the agent, in the same process.
readonly agent=amazon-cloudwat
# How long the process of an agent that is up has run, in seconds. One that can't use its config ends sooner.
readonly settled=5

is_up() {
  local pid seconds name
  pid=$(systemctl show "$unit" --property=MainPID --value) || return 1
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  read -r seconds name < <(ps -o etimes=,comm= -p "$pid") || return 1
  [[ $name == "$agent" ]] && ((seconds >= settled))
}

deadline=$((SECONDS + ${1:-0}))
until is_up; do
  if ((SECONDS >= deadline)); then
    echo "$unit doesn't run, or not for $settled seconds yet. The end of its journal:"
    journalctl --unit="$unit" --lines=20 --output=cat --no-pager
    exit 1
  fi
  sleep 1
done
