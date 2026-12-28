# @summary: Drain runnerd when the Auto Scaling group ends the host, and keep it down from then on.
#
# runnerd-drain.service runs runnerd-drain.sh from boot. The script waits for the instance metadata to say that the
# group is ending the host, stops runnerd, which drains, holds the termination with heartbeats, and completes the
# lifecycle action once runnerd has stopped.
#
# HOW A TERMINATING HOST STAYS DRAINED
#
# decided: a marker file, and a drop-in for runnerd.service with ConditionPathExists=! on it. The script creates the
# marker before it stops runnerd. systemd checks the condition whenever it is about to start the unit, whoever asked and
# whenever: `ih-github runnerd-host`, Restart=, a boot, a person. While the marker is there the start is skipped, and
# `systemctl start` still exits 0. profile::runnerd_host also gives the marker's path to the command, which then leaves
# the host as it is and exits 0, so the Puppet run changes nothing and doesn't fail. What doesn't hold:
#
#   - The command's own look alone. If the group ends the host right after that look, the command goes on to the start.
#   - A mask. The command unmasks the unit before it starts it.
#   - A fact or a file that the catalog reads: a run under way compiled its catalog before the host was terminating.
#
# The marker is under /var/lib and not /run, so that it outlives a reboot: a terminating host never comes back.
#
# decided: the drain polls every 10 s, records a heartbeat every 5 minutes (the hook's timeout is 30), and tries a
# failed call again at the next poll. It retries the completion for as long as the host lives: it records no heartbeat
# by then, so the group ends the host 30 minutes after the last one at the latest.
#
# The drain itself may be restarted at any time, by Puppet or by needrestart: it takes up where it was.
#
# @param aws_region
#   The region of the host's Auto Scaling group.
# @param asg_name
#   The host's Auto Scaling group. The host's role can't look it up.
# @param termination_hook_name
#   The group's termination lifecycle hook, whose action the drain completes.
# @param instance_id
#   This instance.
class profile::runnerd_host::drain (
  String[1] $aws_region,
  String[1] $asg_name,
  String[1] $termination_hook_name,
  String[1] $instance_id,
) {

  $script = '/usr/local/sbin/runnerd-drain'
  $environment_file = '/etc/runnerd/drain.env'
  $service_file = '/etc/systemd/system/runnerd-drain.service'
  $drop_in_directory = '/etc/systemd/system/runnerd.service.d'
  $drop_in = "${drop_in_directory}/50-runnerd-drain.conf"

  # The unit's StateDirectory= creates the marker's directory.
  $state_directory = 'runnerd-drain'
  $marker = "/var/lib/${state_directory}/terminating"

  $environment = {
    'AWS_REGION'          => $aws_region,
    'ASG_NAME'            => $asg_name,
    'LIFECYCLE_HOOK_NAME' => $termination_hook_name,
    'INSTANCE_ID'         => $instance_id,
    'TERMINATING_MARKER'  => $marker,
  }

  stdlib::ensure_packages(['curl'])

  file { $script:
    ensure => file,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
    source => 'puppet:///modules/profile/runnerd_host/runnerd-drain.sh',
  }

  file { $environment_file:
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => template('profile/runnerd_host/drain.env.erb'),
  }

  file { $service_file:
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => template('profile/runnerd_host/runnerd-drain.service.erb'),
  }

  file { $drop_in_directory:
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  file { $drop_in:
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => template('profile/runnerd_host/runnerd-drop-in.conf.erb'),
  }

  exec { 'runnerd-drain-daemon-reload':
    command     => '/usr/bin/systemctl daemon-reload',
    refreshonly => true,
    subscribe   => [
      File[$service_file],
      File[$drop_in],
    ],
  }

  # profile::packages installs the AWS CLI. The whole class, because which packages it has is Hiera's to say.
  service { 'runnerd-drain.service':
    ensure    => running,
    enable    => true,
    require   => [
      Class['profile::packages'],
      Package['curl'],
      Exec['runnerd-drain-daemon-reload'],
    ],
    subscribe => [
      File[$script],
      File[$environment_file],
      File[$service_file],
    ],
  }
}
