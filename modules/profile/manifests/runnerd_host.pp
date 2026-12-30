# @summary: A runnerd host: GitHub Actions runners, a VM per job.
#
# terraform-aws-actions-runner's runnerd mode launches the host, and passes what differs per pool in the host's
# `runnerd` fact. One command of infrahouse-toolkit makes a runner host out of it: `ih-github runnerd-host`. It installs
# Multipass and runnerd, gets the pool's slot image, makes the host's slots from it, the VMs that the jobs run in, and
# starts runnerd. On a host whose image came with its slots, it writes runnerd's config and starts runnerd. Its page
# says what it does on each kind of host, what it refuses, and what it writes: runnerd's config,
# /etc/runnerd/runnerd.json, is the command's too.
#
# What is Puppet's: the command's settings, the call, and what has to be there before runnerd's first start: the drain,
# needrestart's exemptions and UTC. And the CloudWatch agent, which ships the host's logs if the fact names a log group:
# see profile::runnerd_host::cloudwatch_agent. It runs before the call, so what the call prints outlives the host.
#
# NEVER A RESTART. runnerd holds the sessions of the running jobs, and it needs the rules' unit and multipassd: a
# restart of any of the three drains runnerd first, for as long as its longest job. So Puppet has no resource for them:
# they are the command's, which never restarts or stops one. Nothing may notify the call, or a class that contains it,
# and the call subscribes to nothing. Changed settings change nothing on a host whose runnerd has started: they reach
# new hosts only. needrestart is told the same, below.
#
# A TERMINATING HOST STAYS DRAINED: see profile::runnerd_host::drain, which has to be in place before runnerd starts.
#
# @param slot_host
#   The slots' name: `<slot_host>-1` to `<slot_host>-<slots>`. An image that ships its slots has built them under this
#   name.
# @param runnerd_commit
#   The commit of runnerd that a host installs. A new one reaches new hosts only.
class profile::runnerd_host (
  String[1]                   $slot_host      = 'runnerd',
  Pattern[/\A[0-9a-f]{40}\z/] $runnerd_commit = '57a05bfbfdfde142319d59779e9e8a861e66c764',
) {

  $runnerd = $facts['runnerd'] ? {
    Hash    => $facts['runnerd'],
    default => fail("The fact 'runnerd' must be a Hash, got ${type($facts['runnerd'], 'generalized')}"),
  }

  # decided: Puppet checks the three keys that the drain needs and the one that is only its own, the log group, and
  # nothing else of the fact. If one is wrong, there is no catalog, and so no call. The other keys are the command's to
  # check: it knows which ones this host needs, and names every one that is missing or wrong. So one mistake never gets
  # two messages.
  $drain_problems = ['aws_region', 'asg_name', 'termination_hook_name'].map |$key| {
    $runnerd[$key] ? {
      String[1] => undef,
      # Of a null inside a structured fact, Puppet makes an empty string.
      undef     => "it has no ${key}",
      ''        => "it has no ${key}",
      default   => "${key} must be a string, got ${type($runnerd[$key], 'generalized')}",
    }
  }.filter |$problem| { $problem =~ NotUndef }

  # decided: a host may have no log group, and then ships nothing. A value that is no string is a mistake, and not taken
  # for none: the pool asked for logs, and nobody would see that there are none.
  $log_group = $runnerd['cloudwatch_log_group']
  $log_group_problems = $log_group ? {
    Optional[String] => [],
    default          => ["cloudwatch_log_group must be a string, got ${type($log_group, 'generalized')}"],
  }

  $problems = $drain_problems + $log_group_problems
  unless empty($problems) {
    fail("The fact 'runnerd' is wrong: ${join($problems, '; ')}")
  }

  $instance_id = $facts.dig('ec2_metadata', 'instance-id')
  unless $instance_id =~ String[1] {
    fail("The fact 'ec2_metadata' has no instance-id")
  }

  class { 'profile::runnerd_host::release_source':
    stage => init,
  }

  # Not only `if $log_group`: an empty string is true in Puppet, and that is what it makes of a null in the fact.
  if $log_group =~ String[1] {
    class { 'profile::runnerd_host::cloudwatch_agent':
      cloudwatch_log_group => $log_group,
      aws_region           => $runnerd['aws_region'],
    }
  }

  class { 'profile::runnerd_host::drain':
    aws_region            => $runnerd['aws_region'],
    asg_name              => $runnerd['asg_name'],
    termination_hook_name => $runnerd['termination_hook_name'],
    instance_id           => $instance_id,
  }

  # The whole fact, as the host has it: terraform-aws-actions-runner's docs/runnerd.md tables its keys ("The host's
  # Puppet role and facts"), and the command ignores one that it doesn't know. The last four are Puppet's own. None is a
  # secret.
  $settings = $runnerd + {
    'slot_host'          => $slot_host,
    # The slots have the same names on every host. The prefix is what tells the hosts' runners apart.
    'runner_prefix'      => $instance_id,
    'runnerd_commit'     => $runnerd_commit,
    'terminating_marker' => $profile::runnerd_host::drain::marker,
  }
  $settings_file = '/etc/runnerd/host.json'

  file { '/etc/runnerd':
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  file { $settings_file:
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => stdlib::to_json_pretty($settings),
  }

  # needrestart is declared via ensure_packages because profile::github_runner::service and profile::elastic::service
  # declare it too.
  stdlib::ensure_packages(['needrestart'])

  file { '/etc/needrestart/conf.d/90-runnerd-host.conf':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    source  => 'puppet:///modules/profile/runnerd_host/needrestart-90-runnerd-host.conf',
    require => Package['needrestart'],
  }

  # Before runnerd starts: a process keeps the time zone it started with, and nothing restarts runnerd.
  exec { 'runnerd-host-utc':
    command => '/usr/bin/timedatectl set-timezone Etc/UTC',
    unless  => '/usr/bin/timedatectl show --property=Timezone | /usr/bin/grep -qx Timezone=Etc/UTC',
  }

  # decided: how long a host waits for another host's slot image, in seconds. It is the command's own default, given
  # here because Puppet's limit below has to fit it. No parameter: the launch hook ends any pool's host 1800 seconds
  # after its launch, and the longest start that still has to succeed waits this long and then builds the image itself.
  $image_timeout = 900

  # decided: a run is skipped once systemd says that runnerd is up and that its unit is enabled: the command would find
  # nothing to do. Any other answer, or none within 30 seconds, runs the command, which looks for itself. Enabled too,
  # because a run that was cut off right after runnerd's start leaves that to the next one.
  $ask_systemd = '/usr/bin/timeout 30 /usr/bin/systemctl'

  # `require` orders, and never runs it again: runnerd's first start finds all of these in place.
  exec { 'runnerd-host':
    command   => [
      '/usr/local/bin/ih-github',
      'runnerd-host',
      '--settings',
      $settings_file,
      '--image-timeout',
      String($image_timeout),
    ],
    unless    => join(
      [
        "${ask_systemd} is-active --quiet runnerd.service",
        "${ask_systemd} is-enabled --quiet runnerd.service",
      ],
      ' && '
    ),
    # Each step has its line, with its seconds, also in a run that succeeds. As warnings: Puppet prints a notice to
    # stdout, which cron's `ih-puppet --quiet` drops, and all that was left of a failure would be "returned 1".
    logoutput => true,
    loglevel  => warning,
    # The command has a limit for each of its steps, and says which one ran out. This one is only for a command that
    # hangs, so it is above all of them: 10770 seconds and the wait for an image, a minute more if dpkg has to end
    # first, and some to spare.
    timeout   => $image_timeout + 11100,
    require   => [
      Package['infrahouse-toolkit'],
      File[$settings_file],
      File['/etc/needrestart/conf.d/90-runnerd-host.conf'],
      Exec['runnerd-host-utc'],
      Class['profile::runnerd_host::drain'],
    ],
  }
}
