#!/bin/bash
# runnerd-drain -- managed by Puppet (profile::runnerd_host::drain). Do not edit.
#
# Ends a runnerd host gracefully when its Auto Scaling group terminates it. runnerd-drain.service runs it from boot:
#
#   1. Wait until the instance metadata says the group is ending this host.
#   2. Create the marker that keeps runnerd from starting again, then stop runnerd without waiting for it. The first
#      SIGTERM drains it: idle runners go, busy ones finish their job.
#   3. Hold the termination with lifecycle heartbeats until runnerd has stopped.
#   4. Complete the lifecycle action, and the group ends the host.
#
# The host's role may record heartbeats and complete the action on its own group, and nothing else: it can't look up the
# group, the instance's lifecycle state or its tags. So the names come from the unit's environment file, and the
# lifecycle state from the instance metadata.
#
# Killed or restarted at any point, it takes up where it was: the marker says that the host is terminating, and
# runnerd's own state says what is left to do.

# Not -e: an error is logged and tried again, it never ends the script.
set -uo pipefail

# Ended by one of these before the completion, exit non-zero: systemd takes a process that such a signal ends for one
# that is done, and wouldn't start it again.
trap 'exit 1' HUP INT TERM

# How often to look at the lifecycle state, then at runnerd, and to retry whatever failed.
readonly POLL_SECONDS=10
# Polls between two heartbeats: 5 minutes. The hook's heartbeat timeout is 30, so several can fail in a row. Counted in
# polls and not by the clock, which chrony may step.
readonly HEARTBEAT_POLLS=30
readonly IMDS=http://169.254.169.254/latest

: "${AWS_REGION:?}" "${ASG_NAME:?}" "${LIFECYCLE_HOOK_NAME:?}" "${INSTANCE_ID:?}" "${TERMINATING_MARKER:?}"

log() {
  printf '%s\n' "$*"
}

# The lifecycle state the group is moving this instance to, or curl's error message and a failure.
target_lifecycle_state() {
  local token
  token=$(/usr/bin/curl --silent --show-error --fail --max-time 5 --request PUT \
    --header 'X-aws-ec2-metadata-token-ttl-seconds: 60' "$IMDS/api/token" 2>&1) || {
    printf '%s' "$token"
    return 1
  }
  /usr/bin/curl --silent --show-error --fail --max-time 5 \
    --header "X-aws-ec2-metadata-token: $token" "$IMDS/meta-data/autoscaling/target-lifecycle-state" 2>&1
}

# A lifecycle call on this instance's action: the subcommand, then its own options.
lifecycle_action() {
  local subcommand=$1
  shift
  /usr/local/bin/aws autoscaling "$subcommand" \
    --region "$AWS_REGION" \
    --auto-scaling-group-name "$ASG_NAME" \
    --lifecycle-hook-name "$LIFECYCLE_HOOK_NAME" \
    --instance-id "$INSTANCE_ID" \
    --cli-connect-timeout 10 \
    --cli-read-timeout 20 \
    "$@" 2>&1
}

# Return once the group is ending this host. Each new state, and each new error, is logged once.
wait_for_termination() {
  local answer previous=''
  while true; do
    if answer=$(target_lifecycle_state); then
      [[ "$answer" == "$previous" ]] || log "target lifecycle state: $answer"
      [[ "$answer" != Terminated ]] || return 0
    elif [[ "$answer" != "$previous" ]]; then
      log "can't read the target lifecycle state, trying every ${POLL_SECONDS} s: $answer"
    fi
    previous=$answer
    /bin/sleep "$POLL_SECONDS"
  done
}

# From here on nothing starts runnerd: its unit's drop-in has ConditionPathExists=! on this file.
keep_runnerd_down() {
  local error
  [[ -e "$TERMINATING_MARKER" ]] && return 0
  if error=$( { : > "$TERMINATING_MARKER"; } 2>&1); then
    log "created $TERMINATING_MARKER: runnerd doesn't start on this host again"
  else
    log "can't create $TERMINATING_MARKER, trying again in ${POLL_SECONDS} s: $error"
    return 1
  fi
}

# Drain runnerd, and return once it has stopped.
drain_runnerd() {
  local state previous='' error polls_to_heartbeat=0
  while true; do
    if keep_runnerd_down; then
      state=$(/usr/bin/systemctl is-active runnerd.service 2>&1)
      [[ "$state" == "$previous" ]] || log "runnerd.service: $state"
      previous=$state
      case "$state" in
        inactive | failed)
          return 0
          ;;
        active | activating | reloading)
          # activating is also a runnerd that failed and waits for its Restart=, which a stop cancels. One stop does it:
          # runnerd is found here again only if a start replaced the stop before systemd acted on it. Then it has had no
          # SIGTERM, so this never sends it a second one, which would end the jobs.
          log "stopping runnerd: idle runners go, busy ones finish their job"
          error=$(/usr/bin/systemctl stop --no-block runnerd.service 2>&1) ||
            log "can't stop runnerd, trying again in ${POLL_SECONDS} s: $error"
          ;;
      esac
    fi

    if ((polls_to_heartbeat <= 0)); then
      if error=$(lifecycle_action record-lifecycle-action-heartbeat); then
        log "recorded a heartbeat of the lifecycle hook $LIFECYCLE_HOOK_NAME"
        polls_to_heartbeat=$HEARTBEAT_POLLS
      else
        log "can't record a heartbeat, trying again in ${POLL_SECONDS} s: $error"
      fi
    fi
    /bin/sleep "$POLL_SECONDS"
    ((polls_to_heartbeat -= 1))
  done
}

# Complete the lifecycle action. With no heartbeats any more this can't go on for long: the group ends the host at the
# hook's heartbeat timeout, 30 minutes after the last one, whether or not a call gets through.
complete_termination() {
  local error
  until error=$(lifecycle_action complete-lifecycle-action --lifecycle-action-result CONTINUE); do
    log "can't complete the lifecycle action, trying again in ${POLL_SECONDS} s: $error"
    /bin/sleep "$POLL_SECONDS"
  done
  log "completed the lifecycle action with CONTINUE: the group ends this host now"
}

if [[ -e "$TERMINATING_MARKER" ]]; then
  log "this host is terminating: $TERMINATING_MARKER is there"
else
  wait_for_termination
fi
drain_runnerd
complete_termination
