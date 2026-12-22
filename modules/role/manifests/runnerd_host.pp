# @summary: Puppet role for a runnerd host: GitHub Actions runners, a VM per job.
#
# For the hosts that terraform-aws-actions-runner launches in its runnerd mode. Jobs run in the host's VMs, so the host
# has no Docker, no runner and no job hooks of its own, and no MTA.
class role::runnerd_host () {

  include 'profile::base'
  include 'profile::runnerd_host'
}
