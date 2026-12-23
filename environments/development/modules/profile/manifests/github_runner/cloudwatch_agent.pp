# @summary: ships a runner host's logs to CloudWatch and publishes its metrics, disk use among them.
#
# Wraps the shared class profile::cloudwatch_agent. Until terraform-aws-actions-runner passes a log group, this class
# adds no resource.
#
# The rest of this header is the contract with terraform-aws-actions-runner (SEC-124).
#
# The fact `github_runner`, a structured one:
#
#   cloudwatch_log_group   The log group's name. It turns the agent on: without it, or with an empty one, the host gets
#                          no agent. The module creates the group.
#   cloudwatch_namespace   The metrics' namespace. 'GitHubRunners/System' if it isn't set.
#
# Disk use, in that namespace, read every 300 seconds, in percent:
#
#   The group's            DISK_USED_PERCENT with one dimension, AutoScalingGroupName. Every host of the group adds its
#                          reading to this one series, so its Maximum is the group's fullest disk.
#   The host's             DISK_USED_PERCENT with the dimensions InstanceId, AutoScalingGroupName, environment, path,
#                          device and fstype. The path is always '/'.
#
# Every other metric of the shared class has the same two kinds of series: the agent can't aggregate only one.
#
# The log streams, all in that log group:
#
#   <instance ID>/auth/ssh           /var/log/auth.log
#   <instance ID>/system/syslog      /var/log/syslog
#   <instance ID>/system/kernel      /var/log/kern.log
#   <instance ID>/system/packages    /var/log/dpkg.log
#   <instance ID>/cloudwatch/agent   the agent's own log
#   <instance ID>/audit/security     /var/log/audit/audit.log. A runner host has no auditd, so it has no such stream.
#
# What the host's role must be allowed:
#
#   logs:CreateLogStream, logs:PutLogEvents and logs:DescribeLogStreams, on that log group and its streams
#   cloudwatch:PutMetricData, in that namespace
#   ec2:DescribeTags, on *. The agent reads the group's name from the host's tags, and publishes no metric before it
#   has it. The module's instance profile allows it already.
#
class profile::github_runner::cloudwatch_agent {

  $cloudwatch_log_group = $facts.dig('github_runner', 'cloudwatch_log_group')

  # Not only `if $cloudwatch_log_group`: an empty string is true in Puppet, and the agent would refuse its config.
  if $cloudwatch_log_group =~ String[1] {

    class { 'profile::cloudwatch_agent':
      cloudwatch_log_group   => $cloudwatch_log_group,
      cloudwatch_namespace   => pick($facts.dig('github_runner', 'cloudwatch_namespace'), 'GitHubRunners/System'),
      aggregation_dimensions => [['AutoScalingGroupName']],
      # No auditd here: its count would always be 0, and look like an outage.
      common_procstat        => [],
      # A host whose agent fails is abandoned, so it shouldn't have registered with GitHub first. `before` only orders:
      # no change of the agent reaches the runner.
      before                 => Class['profile::github_runner::register'],
    }

  }
}
