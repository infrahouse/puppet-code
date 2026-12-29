# Shared CloudWatch agent base class
#
# Provides common resources and configuration for CloudWatch agent:
# - CloudWatch agent package, user, and service
# - Systemd drop-in for supplementary groups (adm group for log access)
# - Monitoring script
# - Common logs and metrics configuration. A role whose hosts may publish no
#   metric gets a config with logs only: see cloudwatch_namespace.
#
# Service-specific classes should include this class and pass their
# extra_logs and extra_procstat parameters for service-specific collection.
#
# A change of the rendered config restarts the agent on every host of the roles
# that use this class, so a parameter's default leaves the config as it is.
#
# @param cloudwatch_log_group CloudWatch log group name (required)
# @param cloudwatch_namespace CloudWatch metrics namespace (required). false: the
#   config has no metrics section, and the agent publishes none.
# @param aws_region Region that the agent sends to. undef: the config names none,
#   and the agent takes the instance's own.
# @param must_run Whether a run fails unless the agent was started with the
#   config as it is and stays up, for a role that lets nothing after this class
#   happen without it. Every run then tries again whatever is missing, and a
#   change of the package restarts the agent. false: each step is taken once,
#   when its file changes, so a run that follows a failed one succeeds.
# @param common_logs Array of log configs that every service ships [{path, stream}]
# @param extra_logs Array of service-specific log configs [{path, stream}]
# @param extra_procstat Array of additional process patterns to monitor
# @param common_procstat Array of process patterns that every service monitors.
#   Empty for a role whose hosts have no auditd, where its count is always 0.
# @param audit_log_file Path to the audit log file
# @param audit_log_dir Path to the audit log directory
# @param config_file Path to the CloudWatch agent config file
# @param aggregation_dimensions Array of arrays of dimension names. For each
#   inner array, the agent publishes every metric once more, with only these
#   dimensions: [['AutoScalingGroupName']] adds a series per metric for the
#   whole group. It can't be limited to one metric. Empty: per host only.
#
class profile::cloudwatch_agent (
  String $cloudwatch_log_group,
  Variant[String, Boolean[false]] $cloudwatch_namespace,
  Optional[Pattern[/\A[a-z0-9-]+\z/]] $aws_region = undef,
  Boolean $must_run             = false,
  Array  $common_logs           = [
    { 'path' => '/var/log/audit/audit.log', 'stream' => 'audit/security' },
    { 'path' => '/var/log/auth.log', 'stream' => 'auth/ssh' },
    { 'path' => '/var/log/syslog', 'stream' => 'system/syslog' },
    { 'path' => '/var/log/kern.log', 'stream' => 'system/kernel' },
    { 'path' => '/var/log/dpkg.log', 'stream' => 'system/packages' },
    { 'path' => '/opt/aws/amazon-cloudwatch-agent/logs/amazon-cloudwatch-agent.log', 'stream' => 'cloudwatch/agent' },
  ],
  Array  $extra_logs            = [],
  Array  $extra_procstat        = [],
  Array  $common_procstat       = ['auditd'],
  String $audit_log_file        = '/var/log/audit/audit.log',
  String $audit_log_dir         = '/var/log/audit',
  String $config_file           = '/etc/aws/amazon-cloudwatch-agent.json',
  Array[Array[String[1]]] $aggregation_dimensions = [],
) {

  # Merge common + service-specific
  $all_logs = $common_logs + $extra_logs
  $all_procstat = $common_procstat + $extra_procstat

  # Ensure the CloudWatch agent package is installed
  package { 'amazon-cloudwatch-agent':
    ensure => installed,
  }

  # Add cwagent user to groups needed to read log files
  # adm: for /var/log/syslog, /var/log/auth.log, /var/log/kern.log
  user { 'cwagent':
    ensure     => present,
    groups     => ['adm'],
    membership => minimum,
    require    => Package['amazon-cloudwatch-agent'],
  }

  # Ensure config directory exists
  file { '/etc/aws':
    ensure  => directory,
    owner   => 'root',
    group   => 'root',
    mode    => '0755',
    require => Package['amazon-cloudwatch-agent'],
  }

  # Systemd drop-in to ensure CloudWatch agent gets supplementary groups
  # The default unit file doesn't call initgroups(), so we must specify groups explicitly
  file { '/etc/systemd/system/amazon-cloudwatch-agent.service.d':
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  file { '/etc/systemd/system/amazon-cloudwatch-agent.service.d/groups.conf':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => "[Service]\nSupplementaryGroups=adm\n",
    require => File['/etc/systemd/system/amazon-cloudwatch-agent.service.d'],
    notify  => Exec['systemctl-daemon-reload-cloudwatch'],
  }

  exec { 'systemctl-daemon-reload-cloudwatch':
    command     => '/bin/systemctl daemon-reload',
    refreshonly => true,
  }

  # Monitoring script for checking CloudWatch agent status
  file { '/usr/local/bin/check-cloudwatch-agent':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0755',
    content => '#!/bin/bash
# Check CloudWatch agent status
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
  -a query -m ec2
',
  }

  # Deploy CloudWatch agent configuration
  file { $config_file:
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0640',
    content => template('profile/cloudwatch_agent/amazon-cloudwatch-agent.json.erb'),
    require => [
      File['/etc/aws'],
      Package['amazon-cloudwatch-agent'],
    ],
    notify  => Exec['configure-cloudwatch-agent'],
  }

  # Configure the CloudWatch agent (triggered by config file changes)
  exec { 'configure-cloudwatch-agent':
    command     => "/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
-a fetch-config -m ec2 -c file:${config_file}",
    refreshonly => true,
    require     => [
      File['/etc/aws'],
      User['cwagent'],
    ],
    notify      => Service['amazon-cloudwatch-agent'],
  }

  # Manage the CloudWatch agent service
  # Subscribe to daemon-reload to restart after systemd config changes
  service { 'amazon-cloudwatch-agent':
    ensure    => running,
    enable    => true,
    require   => [
      Package['amazon-cloudwatch-agent'],
      User['cwagent'],
      Exec['configure-cloudwatch-agent'],
    ],
    subscribe => Exec['systemctl-daemon-reload-cloudwatch'],
  }

  # Everything above acts on a change that it sees once. ih-puppet applies every catalog twice and returns what the
  # second one does, so a refused config or a failed restart that only the first one sees is no failure. The script
  # knows what the agent was started with, and does again whatever is missing.
  if $must_run {
    Package['amazon-cloudwatch-agent'] ~> Service['amazon-cloudwatch-agent']

    file { '/usr/local/bin/cloudwatch-agent-up':
      ensure => file,
      owner  => 'root',
      group  => 'root',
      mode   => '0755',
      source => 'puppet:///modules/profile/cloudwatch_agent/cloudwatch-agent-up.sh',
      before => Service['amazon-cloudwatch-agent'],
    }

    # With `-`: an agent whose start couldn't be noted starts all the same, and the script restarts it.
    file { '/etc/systemd/system/amazon-cloudwatch-agent.service.d/must-run.conf':
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0644',
      content => "[Service]\nExecStartPre=-/usr/local/bin/cloudwatch-agent-up record\n",
      require => File['/etc/systemd/system/amazon-cloudwatch-agent.service.d'],
      notify  => Exec['systemctl-daemon-reload-cloudwatch'],
    }

    # As warnings: Puppet prints a notice to stdout, which cron's `ih-puppet --quiet` drops, and with it the reason.
    # The script has its own limits, 10 and 40 seconds. Puppet's is only for one that hangs all the same.
    exec { 'cloudwatch-agent-up':
      command  => '/usr/local/bin/cloudwatch-agent-up apply',
      unless   => '/usr/local/bin/cloudwatch-agent-up check',
      timeout  => 60,
      loglevel => warning,
      require  => [
        File['/usr/local/bin/cloudwatch-agent-up'],
        Service['amazon-cloudwatch-agent'],
      ],
    }
  }
}
