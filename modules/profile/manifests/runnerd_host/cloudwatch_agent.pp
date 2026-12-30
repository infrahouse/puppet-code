# @summary: Ships a runnerd host's logs to its pool's CloudWatch log group.
#
# A host is a Spot instance: when its group ends it, its disk goes, and with it the bootstrap's output and the journal.
# That is worst for a host that never gets ready, which the launch hook abandons. Its reasons are in the group then.
#
# Wraps the shared class profile::cloudwatch_agent. profile::runnerd_host declares this one only on a host whose fact
# names a log group.
#
# The next part of this header is the contract with terraform-aws-actions-runner (SEC-95): its docs/runnerd.md, "The
# hosts' logs".
#
# The fact `runnerd`:
#
#   cloudwatch_log_group   The log group's name. It turns the agent on: without it, or with an empty one, the host gets
#                          no agent. The module creates the group, before the first host.
#   aws_region             The log group's region.
#
# Both go into the agent's config as they are, so a value that no log group or region can have fails the run.
#
# The log streams, all in that log group:
#
#   <instance ID>/bootstrap/output   /var/log/cloud-init-output.log: the bootstrap's output, with Puppet's, and through
#                                    Puppet what `ih-github runnerd-host` printed, and the ready script's lines
#   <instance ID>/system/syslog      /var/log/syslog: what rsyslog has of the journal, with the lines of runnerd,
#                                    multipassd, the drain and the kernel
#   <instance ID>/auth/ssh           /var/log/auth.log
#   <instance ID>/system/packages    /var/log/dpkg.log
#   <instance ID>/cloudwatch/agent   the agent's own log
#
# What isn't in the group: a start that fails before the agent runs, in cloud-init's packages, in a catalog that doesn't
# compile, or in the agent's own install. And Puppet prints the lines of `ih-github runnerd-host` only when that ends:
# of a call that still works when the launch hook ends the host, the group has what syslog has.
#
# What the host's role must be allowed:
#
#   logs:CreateLogStream and logs:PutLogEvents, on that log group's streams
#
# And nothing else, so the agent's config has no metrics, no retention and no dimension that the agent reads from EC2's
# tags. The module's role refuses the calls that any of them makes.
#
# decided: the files beside the bootstrap's output and syslog. auth.log has what an SSM session ran with sudo, and every
# change of a user, which syslog leaves out. dpkg.log has the version of every package, and when it came. The agent's
# own log says what the agent couldn't read or send. Not kern.log: syslog has the same lines. Not the audit log: the
# host has no auditd.
#
# decided: the streams' names. Each begins with the instance's ID, and the four files that other roles ship too have the
# same names there. `auth/ssh` is one of them, though a host takes no SSH.
#
# decided: a host whose agent can't be installed, configured or started fails its run, before the call. runnerd doesn't
# start, no runner registers, the bootstrap ends there, and the group abandons the host. That is what any other failure
# of the role does. A host that went on would have to hide the failure from the run, or be abandoned all the same, with
# its runners registered and perhaps at work. `must_run` makes it so in every run, until the agent has taken its config
# and stays up. An agent that runs and can't send is no failure: it tries again.
#
# The agent never restarts runnerd, the rules' unit or multipassd, nor calls the command again: `before` only orders,
# and a change of its config, its package or its unit restarts the agent alone. On a host that serves already, the call
# is skipped.
#
# A JOB CAN WRITE HERE, any text and in any amount. runnerd copies the runner's output to the journal from a file that
# the job can write to: a line that begins with `[<slot>]` proves nothing about what a runner did. journald's rate limit
# doesn't hold these lines back, because journald passes a line on to syslog before it counts it. What bounds them is
# the host's free disk, which syslog fills.
#
# @param cloudwatch_log_group
#   The log group's name.
# @param aws_region
#   The log group's region. The agent is told, and doesn't have to ask the instance metadata for it.
class profile::runnerd_host::cloudwatch_agent (
  Pattern[/\A[-\w.\/#]{1,512}\z/] $cloudwatch_log_group,
  Pattern[/\A[a-z0-9-]+\z/] $aws_region,
) {

  class { 'profile::cloudwatch_agent':
    cloudwatch_log_group => $cloudwatch_log_group,
    # The host's role may publish no metric.
    cloudwatch_namespace => false,
    aws_region           => $aws_region,
    must_run             => true,
    common_logs          => [
      { 'path' => '/var/log/cloud-init-output.log', 'stream' => 'bootstrap/output' },
      { 'path' => '/var/log/syslog', 'stream' => 'system/syslog' },
      { 'path' => '/var/log/auth.log', 'stream' => 'auth/ssh' },
      { 'path' => '/var/log/dpkg.log', 'stream' => 'system/packages' },
      { 'path' => '/opt/aws/amazon-cloudwatch-agent/logs/amazon-cloudwatch-agent.log', 'stream' => 'cloudwatch/agent' },
    ],
    before               => Exec['runnerd-host'],
  }
}
