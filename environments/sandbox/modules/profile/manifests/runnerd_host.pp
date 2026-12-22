# @summary: A runnerd host: GitHub Actions runners, a VM per job.
#
# terraform-aws-actions-runner's runnerd mode launches the host from an image that has everything runnerd needs but its
# config: Multipass, runnerd in /root/runnerd, the slots built and snapshotted, the slots' firewall rules and both
# units. This class writes the config from the host's `runnerd` fact, then enables and starts runnerd. The image leaves
# runnerd disabled: started on the image's build config, it would keep that config, because nothing restarts it.
#
# NEVER A RESTART. runnerd holds the sessions of the running jobs, and it needs the rules' unit and multipassd: a
# restart of any of the three drains runnerd first, for as long as its longest job. So no resource may notify or
# subscribe Service['runnerd.service'], Service['runnerd-slot-rules.service'] or multipassd, and nothing may notify a
# class that contains them. A changed config waits for runnerd's next start, which is a new host. needrestart is told
# the same, below.
#
# The unit files, Multipass and /root/runnerd are the image's: Puppet manages none of them.
#
# A TERMINATING HOST STAYS DRAINED: see profile::runnerd_host::drain, which has to be in place before runnerd starts.
#
# @param slot_host
#   The name the image's slots are built under: `<slot_host>-1` to `<slot_host>-<slots>`. runnerd finds no slot to
#   restore under any other name.
class profile::runnerd_host (
  String[1] $slot_host = 'runnerd',
) {

  # The fact's keys and types, as terraform-aws-actions-runner's docs/runnerd.md tables them ("The host's Puppet role
  # and facts"). A key that isn't here is ignored: the module may add one before this class reads it, and a host with
  # that module must still converge.
  $fact_types = {
    'github_org_name'        => String[1],
    'github_app_id'          => Integer[1],
    'github_app_kms_key_arn' => String[1],
    'labels'                 => Array[String[1], 1],
    'slots'                  => Integer[1],
    'slot_vcpus'             => Integer[1],
    'slot_memory_gb'         => Integer[1],
    'termination_hook_name'  => String[1],
    'asg_name'               => String[1],
    'aws_region'             => String[1],
  }

  $runnerd = $facts['runnerd'] ? {
    Hash    => $facts['runnerd'],
    default => fail("The fact 'runnerd' must be a Hash, got ${type($facts['runnerd'], 'generalized')}"),
  }

  $fact_errors = $fact_types.filter |$key, $type| { $runnerd[$key] !~ $type }.map |$key, $type| {
    $got = $key in $runnerd ? {
      true  => type($runnerd[$key]),
      false => 'no such key',
    }
    "runnerd.${key} must be ${type}, got ${got}"
  }
  unless empty($fact_errors) {
    fail("The fact 'runnerd' is wrong: ${join($fact_errors, '; ')}")
  }

  $instance_id = $facts.dig('ec2_metadata', 'instance-id')
  unless $instance_id =~ String[1] {
    fail("The fact 'ec2_metadata' has no instance-id")
  }

  class { 'profile::runnerd_host::release_source':
    stage => init,
  }

  class { 'profile::runnerd_host::drain':
    aws_region            => $runnerd['aws_region'],
    asg_name              => $runnerd['asg_name'],
    termination_hook_name => $runnerd['termination_hook_name'],
    instance_id           => $instance_id,
  }

  # `run` reads neither the slots' contents (apt_repositories, packages, prepull_images) nor their disk: the image's
  # build owns them. The config holds no secret: token_command gets a new token each time, and nothing stores it.
  $config = {
    'org'           => $runnerd['github_org_name'],
    'host'          => $slot_host,
    # Every host boots one image, whose slots have the same names. The prefix is what tells the hosts' runners apart.
    'runner_prefix' => $instance_id,
    'multipass'     => '/snap/bin/multipass',
    'slots'         => $runnerd['slots'],
    'cpus'          => $runnerd['slot_vcpus'],
    'memory'        => "${runnerd['slot_memory_gb']}G",
    'cloud_init'    => '/root/runnerd/base.yaml',
    'labels'        => $runnerd['labels'],
    'token_command' => [
      '/usr/local/bin/ih-github',
      'runner-app-token',
      '--app-id',
      String($runnerd['github_app_id']),
      '--kms-key-arn',
      $runnerd['github_app_kms_key_arn'],
      '--org',
      $runnerd['github_org_name'],
    ],
    'reset'         => 'snapshot',
  }

  file { '/etc/runnerd':
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  file { '/etc/runnerd/runnerd.json':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => stdlib::to_json_pretty($config),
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

  service { 'runnerd-slot-rules.service':
    ensure => running,
    enable => true,
  }

  # runnerd's first start reads the host's config, has the command that gets its token, and finds the drain and the
  # needrestart exemption in place. `require` orders, and never restarts.
  service { 'runnerd.service':
    ensure  => running,
    enable  => true,
    require => [
      Package['infrahouse-toolkit'],
      File['/etc/runnerd/runnerd.json'],
      File['/etc/needrestart/conf.d/90-runnerd-host.conf'],
      Exec['runnerd-host-utc'],
      Class['profile::runnerd_host::drain'],
      Service['runnerd-slot-rules.service'],
    ],
  }
}
