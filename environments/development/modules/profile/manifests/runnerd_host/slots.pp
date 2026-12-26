# @summary: A runnerd host installs runnerd and makes its own slots, before runnerd's first start.
#
# It does what runnerd's README does by hand, in its order: "Setup: Linux", steps 2 to 8, and "The slot image". The
# chain at the end of this class is that order. A step that fails skips every one after it, runnerd's start among them.
#
# ONLY ON A HOST THAT HAS TO MAKE ITS SLOTS. profile::runnerd_host looks at the host while it compiles the catalog
# (slots-state.sh), and declares this class only if a slot is missing and runnerd has never started. So once the slots
# are made, nothing here is in the catalog any more: a new pin, or a new release of the rules or the units, reaches new
# hosts only.
#
# EACH STEP RUNS ONCE. A run that failed half-way is followed by another one, for which each step has a guard of its
# own: what the step makes, as the host has it.
#
# NEVER A RESTART: nothing here notifies runnerd's unit, the rules' unit or multipassd, and none of them subscribes to
# anything here. See profile::runnerd_host.
#
# THE STEPS' TIMES, AND WHAT THEY PRINT. run-step.sh ends a step that takes too long, and Puppet's own limit is a minute
# above that. What the step printed is in Puppet's log either way. The launch hook ends the host 1800 seconds after its
# launch, whatever the steps still have.
#
# @param runnerd_commit
#   The commit of runnerd to install.
# @param clone
#   The directory runnerd is cloned to.
# @param records
#   The directory of what this host writes down while it makes its slots. That it is there says that runnerd's clone is
#   the host's own, and not its image's: see slots-state.sh.
# @param image_config
#   The runnerd config that the slot image is made from.
# @param image_file
#   The slot image's file on this host.
# @param image_bucket
#   The pool's bucket, in which its hosts share the slot image.
# @param aws_region
#   The bucket's region.
# @param slots_state_command
#   The command that prints whether the host has its slots: see slots-state.sh.
class profile::runnerd_host::slots (
  Pattern[/\A[0-9a-f]{40}\z/] $runnerd_commit,
  Stdlib::Absolutepath        $clone,
  Stdlib::Absolutepath        $records,
  Hash[String[1], Data]       $image_config,
  Stdlib::Absolutepath        $image_file,
  String[1]                   $image_bucket,
  String[1]                   $aws_region,
  String[1]                   $slots_state_command,
) {

  # decided: how long a host waits for another host's image. The longest start that still has to succeed waits this
  # long, builds the image itself and makes its slots, all within the launch hook's 1800 seconds. An image takes 4
  # minutes to build, so the wait outlasts the build of a host that dies at its end, its lock's lease of a minute, and
  # the build of the host that takes over.
  $image_wait_seconds = 900

  # Puppet runs the scripts from the module. The guards print nothing but ASCII either: see run-step.sh.
  $run_step = "/bin/bash ${find_file('profile/runnerd_host/run-step.sh')}"
  $multipassd_answers = "/bin/bash ${find_file('profile/runnerd_host/multipassd-answers.sh')}"

  # Puppet takes HOME from a command, and the Multipass snap's client and git keep files of their own there. What a step
  # printed goes to Puppet's log also when it succeeds.
  $step = {
    'environment' => ['HOME=/root'],
    'logoutput'   => true,
  }

  # Before the clone: see slots-state.sh.
  file { $records:
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  # --- Multipass ---

  # Not `cloud-init status --wait`, the README's first command: Puppet runs in cloud-init, which would wait for itself.
  exec { 'runnerd-host-snapd':
    *       => $step,
    command => "${run_step} 300 /usr/bin/snap wait system seed.loaded",
    unless  => '/usr/bin/snap get system seed.loaded | /usr/bin/grep -qx true',
    timeout => 360,
  }

  exec { 'runnerd-host-multipass':
    *       => $step,
    command => "${run_step} 900 /usr/bin/snap install multipass",
    unless  => '/usr/bin/snap list multipass | /usr/bin/grep -q ^multipass',
    timeout => 960,
  }

  # A refresh restarts multipassd, and with it runnerd.
  exec { 'runnerd-host-multipass-hold':
    *       => $step,
    command => "${run_step} 60 /usr/bin/snap refresh --hold multipass",
    unless  => '/usr/bin/snap list multipass | /usr/bin/grep -qw held',
    timeout => 120,
  }

  exec { 'runnerd-host-multipassd':
    *       => $step,
    command => "${run_step} 360 ${multipassd_answers} 300",
    unless  => "${multipassd_answers} 0",
    timeout => 420,
  }

  $packages = ['git', 'nftables', 'qemu-utils']
  stdlib::ensure_packages($packages)

  # --- runnerd, its slots' firewall rules and the units ---

  exec { 'runnerd-host-clone':
    *       => $step,
    command => "${run_step} 300 /usr/bin/git clone --quiet https://github.com/infrahouse/runnerd.git ${clone}",
    creates => "${clone}/.git",
    timeout => 360,
  }

  $is_the_commit = "/usr/bin/git -C ${clone} rev-parse HEAD | /usr/bin/grep -x ${runnerd_commit}"
  $not_the_commit = "{ echo '${clone} is not at ${runnerd_commit} after its checkout'; exit 1; }"
  exec { 'runnerd-host-checkout':
    *       => $step,
    command => join(
      [
        "${run_step} 60 /usr/bin/git -C ${clone} checkout --quiet --detach ${runnerd_commit}",
        "{ ${is_the_commit} || ${not_the_commit}; }",
      ],
      ' && '
    ),
    unless  => $is_the_commit,
    timeout => 120,
  }

  $from_clone = {
    '/etc/runnerd/slots.nft'                          => '0644',
    '/etc/runnerd/slots-bridge-name.nft'              => '0644',
    '/etc/runnerd/slots-bridge-ports.nft'             => '0644',
    '/usr/local/sbin/runnerd-slot-rules'              => '0755',
    '/etc/systemd/system/runnerd-slot-rules.service'  => '0644',
    '/etc/systemd/system/runnerd.service'             => '0644',
  }
  $from_clone.each |$path, $mode| {
    file { $path:
      ensure => file,
      owner  => 'root',
      group  => 'root',
      mode   => $mode,
      source => "${clone}/linux/${basename($path)}",
    }
  }

  # Not refreshonly: after a run that failed right here, the files are there already, and nothing would refresh it.
  exec { 'runnerd-host-units':
    *       => $step,
    command => "${run_step} 60 /usr/bin/systemctl daemon-reload",
    onlyif  => join(
      [
        '/usr/bin/systemctl show --property=LoadState,NeedDaemonReload runnerd-slot-rules.service runnerd.service',
        "/usr/bin/grep -qvxE 'LoadState=loaded|NeedDaemonReload=no|'",
      ],
      ' | '
    ),
    timeout => 120,
  }

  # --- The names that the slots' firewall rules go by ---

  # Under other names the rules filter nothing, so no slot is made before this check has passed. It launches a VM of its
  # own and deletes it, and leaves nothing to see. What it said holds for the Multipass it asked, so that is what the
  # record names: the snap's revision.
  $names_record = "${records}/names-checked-for-multipass"
  $multipass_revision = '/usr/bin/readlink /snap/multipass/current'
  exec { 'runnerd-host-names':
    *       => $step,
    command => "${run_step} 600 ${clone}/linux/runnerd-check-names && ${multipass_revision} > ${names_record}",
    unless  => "${multipass_revision} | /usr/bin/cmp --silent - ${names_record}",
    timeout => 660,
  }

  # --- The slot image and the slots ---

  $image_config_file = '/etc/runnerd/image.json'
  file { $image_config_file:
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => stdlib::to_json_pretty($image_config),
  }

  # In the snap's own directory: Multipass can't read an image from elsewhere.
  $image_directory = dirname($image_file)
  file { $image_directory:
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  # The image is this host's once it is newer than all it is made from. The command writes it under another name first,
  # so there is never half an image.
  #
  # Its time: the wait, the image's ID (60 s), runnerd's build, which ends by itself within 3540 s, and 900 s for the
  # upload or the download.
  $image_inputs = [$image_config_file, "${clone}/base.yaml", "${clone}/runnerd.py"]
  exec { 'runnerd-host-image':
    *       => $step,
    command => join(
      [
        "${run_step} 5400 /usr/local/bin/ih-github runner-slot-image",
        "--bucket ${stdlib::shell_escape($image_bucket)}",
        "--region ${stdlib::shell_escape($aws_region)}",
        "--config ${image_config_file}",
        "--output ${image_file}",
        "--timeout ${image_wait_seconds}",
      ],
      ' '
    ),
    unless  => join($image_inputs.map |$input| { "/usr/bin/test ${image_file} -nt ${input}" }, ' && '),
    timeout => 5460,
    require => Package['infrahouse-toolkit'],
  }

  # decided: --force. `build` takes a slot that exists for a built one, also one that a failed build left without its
  # snapshot, and exits 0: runnerd would then start on a slot it can't restore. With --force the slots are always all
  # made anew. runnerd has never started here, so no job runs in them. It ends by itself within 2040 s.
  #
  # Only for slots that are known to be missing. When the guard can't tell, nothing is built, and
  # Exec['runnerd-host-start'] fails with the reason, and doesn't start runnerd.
  exec { 'runnerd-host-slots':
    *       => $step,
    command => "${run_step} 2100 /usr/bin/python3 ${clone}/runnerd.py build --force --config /etc/runnerd/runnerd.json",
    onlyif  => "${slots_state_command} | /usr/bin/grep -qx missing",
    timeout => 2160,
  }

  # --- The order ---

  # The drain first: these steps take minutes, and the group may end the host meanwhile. needrestart's exemptions before
  # the packages, whose install runs it.
  Class['profile::runnerd_host::drain']
  -> File[$records]
  -> Exec['runnerd-host-snapd']
  -> Exec['runnerd-host-multipass']
  -> Exec['runnerd-host-multipass-hold']
  -> Exec['runnerd-host-multipassd']
  -> File['/etc/needrestart/conf.d/90-runnerd-host.conf']
  -> Package[$packages]
  -> Exec['runnerd-host-clone']
  -> Exec['runnerd-host-checkout']
  -> File[$from_clone.keys]
  -> Exec['runnerd-host-units']
  -> Service['runnerd-slot-rules.service']
  -> Exec['runnerd-host-names']
  -> File[$image_config_file, $image_directory]
  -> Exec['runnerd-host-image']
  -> File['/etc/runnerd/runnerd.json']
  -> Exec['runnerd-host-slots']
  -> Exec['runnerd-host-start']
}
