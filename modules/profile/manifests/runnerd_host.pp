# @summary: A runnerd host: GitHub Actions runners, a VM per job.
#
# terraform-aws-actions-runner's runnerd mode launches the host from an ordinary Ubuntu image, and passes what differs
# per pool in the host's `runnerd` fact. This class installs what runnerd needs, writes runnerd's config from the fact,
# makes the host's slots by that config, the VMs that the jobs run in, and then enables and starts runnerd.
#
# THE SLOTS. slots-state.sh looks at the host while the catalog is compiled, and says one of three things:
#
#   - missing: the host has to make its slots. profile::runnerd_host::slots does, and only then is it in the catalog. It
#     has everything that runnerd's README does by hand, from Multipass to the slots.
#   - made: it has made them. Nothing of that class is in the catalog any more, so nothing it made changes again.
#   - shipped: the host booted an image that has it all: Multipass, runnerd in /root/runnerd, the slots, their firewall
#     rules and both units, with runnerd disabled. Puppet manages none of it, and needs none of the fact's keys for the
#     slot image.
#
# decided: an image with runnerd that lacks a slot is refused, before anything changes: one with fewer slots than the
# fact asks for, or with slots of another name. Puppet makes slots with a runnerd it has installed, not with an image's.
#
# NO START WITHOUT THE SLOTS. Whichever it is, one step looks for the slots again and starts runnerd (start-runnerd.sh),
# and nothing else that Puppet does starts it. Unless every slot is there with its snapshot, the step fails: on a new
# host, and on one whose runnerd was stopped or has crashed. It makes no slot: a host that lost one after runnerd had
# started is one to replace. While runnerd stops, it fails too, because a start would wait for the end of the stop. It
# leaves alone a runnerd that is up, and a host that is terminating.
#
# NEVER A RESTART. runnerd holds the sessions of the running jobs, and it needs the rules' unit and multipassd: a
# restart of any of the three drains runnerd first, for as long as its longest job. So no resource may notify or
# subscribe Service['runnerd.service'], Service['runnerd-slot-rules.service'] or multipassd, and nothing may notify a
# class that contains them. A changed config waits for runnerd's next start, which is a new host. needrestart is told
# the same, below.
#
# A TERMINATING HOST STAYS DRAINED: see profile::runnerd_host::drain, which has to be in place before runnerd starts.
#
# @param slot_host
#   The slots' name: `<slot_host>-1` to `<slot_host>-<slots>`. An image that ships its slots has built them under this
#   name, and runnerd finds no slot to restore under any other.
# @param runnerd_commit
#   The commit of runnerd that a host installs. A new one reaches new hosts only: a host that has its slots keeps the
#   runnerd it has.
class profile::runnerd_host (
  String[1]                   $slot_host      = 'runnerd',
  Pattern[/\A[0-9a-f]{40}\z/] $runnerd_commit = '57a05bfbfdfde142319d59779e9e8a861e66c764',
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

  # The keys that only a host that makes its slots needs. An image that ships its slots comes with a fact that may not
  # have them. runnerd checks what is in the lists.
  $slot_image_fact_types = {
    'slot_disk_gb'      => Integer[1],
    'slot_image_bucket' => String[1],
    'packages'          => Array[String[1]],
    'apt_repositories'  => Array[Hash[String[1], Data]],
    'prepull_images'    => Array[String[1]],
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

  # Multipass reads an image only from the snap's own directories.
  $image_file = '/var/snap/multipass/common/slot-cache/slot.qcow2'
  $clone = '/root/runnerd'
  # What a host that makes its slots writes down about it.
  $records = '/var/lib/runnerd-host'
  $slots_state_command = [
    '/bin/bash',
    find_file('profile/runnerd_host/slots-state.sh'),
    $slot_host,
    String($runnerd['slots']),
    $image_file,
    $clone,
    $records,
  ]
  $slots_state = generate(*$slots_state_command)

  # A host whose slots are missing or made has its slots from the slot image, and one with shipped slots hasn't.
  $slots_from_image = $slots_state ? {
    /\A(missing|made)\z/ => true,
    'shipped'            => false,
    default              => fail("slots-state.sh must say missing, made or shipped, got '${slots_state}'"),
  }

  if $slots_from_image {
    # Of a null inside a structured fact, Puppet makes an empty string.
    $missing_keys = $slot_image_fact_types.keys.filter |$key| { $runnerd[$key] in [undef, ''] }
    unless empty($missing_keys) {
      fail("This host makes its own slots, and its fact 'runnerd' has no ${join($missing_keys, ', no ')}")
    }
    $wrong_types = $slot_image_fact_types.filter |$key, $type| { $runnerd[$key] !~ $type }
    $slot_image_fact_errors = $wrong_types.map |$key, $type| {
      "runnerd.${key} must be ${type}, got ${type($runnerd[$key])}"
    }
    unless empty($slot_image_fact_errors) {
      fail("The fact 'runnerd' is wrong: ${join($slot_image_fact_errors, '; ')}")
    }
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

  # The config holds no secret: token_command gets a new token each time, and nothing stores it.
  $config = {
    'org'           => $runnerd['github_org_name'],
    'host'          => $slot_host,
    # The slots have the same names on every host. The prefix is what tells the hosts' runners apart.
    'runner_prefix' => $instance_id,
    'multipass'     => '/snap/bin/multipass',
    'slots'         => $runnerd['slots'],
    'cpus'          => $runnerd['slot_vcpus'],
    'memory'        => "${runnerd['slot_memory_gb']}G",
    'cloud_init'    => "${clone}/base.yaml",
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

  # The slots' contents (apt_repositories, packages, prepull_images) aren't here: the slot image has them.
  $slots_config = $slots_from_image ? {
    true  => {
      'image'      => "file://${image_file}",
      'cloud_init' => "${clone}/slot.yaml",
      'disk'       => "${runnerd['slot_disk_gb']}G",
    },
    false => {},
  }

  if $slots_state == 'missing' {
    # Everything that decides the image's ID is the same on every host with this fact and this commit of runnerd:
    # base.yaml, the disk and the contents, in the fact's order. The image's own slot has the pool's disk, because a
    # smaller one could be too small for the pool's images.
    #
    # decided: cpus and memory, which aren't in the ID, are those the build was measured with, 4 vCPUs and 8 GB, or
    # what the host has if that is less: its vCPUs, and the memory of its slots, none of which exists yet.
    $image_config = $config - ['runner_prefix', 'reset'] + {
      'slots'            => 1,
      'cpus'             => min(4, $facts['processors']['count']),
      'memory'           => "${min(8, $runnerd['slots'] * $runnerd['slot_memory_gb'])}G",
      'disk'             => "${runnerd['slot_disk_gb']}G",
      'apt_repositories' => $runnerd['apt_repositories'],
      'packages'         => $runnerd['packages'],
      'prepull_images'   => $runnerd['prepull_images'],
    }

    class { 'profile::runnerd_host::slots':
      runnerd_commit      => $runnerd_commit,
      clone               => $clone,
      records             => $records,
      image_config        => $image_config,
      image_file          => $image_file,
      image_bucket        => $runnerd['slot_image_bucket'],
      aws_region          => $runnerd['aws_region'],
      slots_state_command => join($slots_state_command.map |$word| { stdlib::shell_escape($word) }, ' '),
    }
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
    content => stdlib::to_json_pretty($config + $slots_config),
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

  # Looks for the slots and starts runnerd, in one step: see start-runnerd.sh, which gives Multipass two minutes to
  # answer. The first start reads the host's config, has the command that gets its token, and finds the drain and the
  # needrestart exemption in place. `require` orders, and never restarts.
  $terminating = $profile::runnerd_host::drain::marker
  $start_runnerd = [
    find_file('profile/runnerd_host/run-step.sh'),
    '240',
    '/bin/bash',
    find_file('profile/runnerd_host/start-runnerd.sh'),
    $slot_host,
    String($runnerd['slots']),
    $terminating,
  ]
  exec { 'runnerd-host-start':
    command   => "/bin/bash ${join($start_runnerd.map |$word| { stdlib::shell_escape($word) }, ' ')}",
    unless    => [
      '/usr/bin/systemctl is-active --quiet runnerd.service',
      "/usr/bin/test -e ${terminating}",
    ],
    logoutput => true,
    timeout   => 300,
    require   => [
      Package['infrahouse-toolkit'],
      File['/etc/runnerd/runnerd.json'],
      File['/etc/needrestart/conf.d/90-runnerd-host.conf'],
      Exec['runnerd-host-utc'],
      Class['profile::runnerd_host::drain'],
      Service['runnerd-slot-rules.service'],
    ],
  }

  # No `ensure => running`: Puppet would start a runnerd that has begun to stop since the step above saw it up, and
  # nobody would look for its slots. Enabled only once it has started: slots-state.sh goes by that.
  service { 'runnerd.service':
    enable  => true,
    require => Exec['runnerd-host-start'],
  }
}
