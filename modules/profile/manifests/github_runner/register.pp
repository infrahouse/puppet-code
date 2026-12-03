# @summary: registers the runner.
#
# Registers the runner with `ih-github runner register` from infrahouse-toolkit
# 2.70.0 or later, in one of two ways, chosen by $token_delivery. On both, the
# toolkit passes the registration token to config.sh only in its environment
# (ACTIONS_RUNNER_INPUT_TOKEN), and no token is on the exec's command line.
#
# @param runner_labels
#   The runner's labels from Hiera. The runner also gets the label
#   instance_id:<instance id> and the labels in the fact `labels`. Empty labels
#   are dropped.
# @param runner_package_directory
#   The directory with the actions runner code, where config.sh is.
# @param token_secret
#   The Secrets Manager secret with the registration token, on the 'secret'
#   path: <registration_token_secret_prefix>-<instance id>.
# @param org
#   The GitHub organization.
# @param url
#   The organization's or the repository's URL the runner registers with.
# @param user
#   The user the runner runs as. config.sh runs as this user on both paths, so
#   the runner's files are its own.
# @param token_delivery
#   How the registration token reaches the instance (SEC-46, slice 3).
#   'ssm': the registration Lambda delivers it over SSM, encrypted to a key the
#   instance makes for that delivery. The exec runs as root, because only root
#   can read that key, and the toolkit runs config.sh as $user. The toolkit
#   waits up to 600 seconds for the delivery, and deletes the key and the
#   ciphertext whatever happens. The wait is that long because Puppet may start
#   it before the Lambda has even asked the instance for the key, and the
#   Lambda delivers within 600 seconds of the launch hook firing, or abandons
#   the instance. Usually the token is already there and the toolkit picks it
#   up at once. The instance role has no access to the token.
#   'secret': the token is in the secret $token_secret, which the instance role
#   can read. The exec runs as $user, and the toolkit deletes the secret after a
#   successful registration. This is how terraform-aws-actions-runner 6.1.0 and
#   older deliver it, and the default.
class profile::github_runner::register (
  $runner_labels,
  $runner_package_directory,
  $token_secret,
  $org,
  $url,
  $user,
  Enum['ssm', 'secret'] $token_delivery = 'secret',
) {

  # The registration needs infrahouse-toolkit 2.70.0 or later: older versions
  # have neither --registration-token-delivery nor --runner-user. The package is
  # `ensure => latest`, and the release repository's latest is 2.70.0 or later,
  # so the exec waits for Puppet to bring the package up to date. If that fails,
  # the exec doesn't run.
  include 'profile::infrahouse_toolkit'

  # Where infrahouse-toolkit's .deb links ih-github.
  $ih_github = '/usr/local/bin/ih-github'
  $exec_path = '/usr/local/bin:/usr/bin:/bin'

  $hostname = $facts['networking']['hostname']
  $instance_id = $facts['ec2_metadata']['instance-id']
  $all_labels = $runner_labels + ["instance_id:${instance_id}"] + $facts['labels']
  # One --label per label. An empty string is true in Puppet, so it's dropped
  # explicitly: in the command it would leave "--label" without a value.
  $labels = $all_labels.filter |$label| { $label =~ NotUndef and $label != '' }
  $labels_arg = join($labels.map |$label| { "--label ${label}" }, ' ')

  if $token_delivery == 'ssm' {
    # Longer than the toolkit's default of 300 seconds: it matches the 600
    # seconds the registration Lambda gives itself from the launch hook firing
    # (see the class doc). Given here so the exec's timeout below visibly
    # covers it.
    $token_wait = 600

    # Runs as root, because only root can read the delivered key; the toolkit
    # runs config.sh as $user. A runner that registered with a delivered token
    # already is a success. The timeout covers the wait and config.sh, inside
    # the bootstrap lifecycle hook's 1200 seconds.
    exec { 'register_runner':
      path    => $exec_path,
      cwd     => $runner_package_directory,
      command => "${ih_github} runner register --registration-token-delivery ssm \
--registration-token-wait ${token_wait} --runner-user ${user} \
--actions-runner-code-path ${runner_package_directory} ${labels_arg} ${url}",
      creates => "${runner_package_directory}/.credentials",
      timeout => 720,
      require => [
        Exec[extract_runner_package],
        Package['infrahouse-toolkit'],
      ],
    }
  }
  else {
    # The toolkit reads the secret and deletes it after a successful
    # registration. A failed registration leaves it for the next run.
    exec { 'register_runner':
      user    => $user,
      path    => $exec_path,
      cwd     => $runner_package_directory,
      command => "${ih_github} runner --registration-token-secret ${token_secret} --org ${org} register \
--registration-token-delivery secret --actions-runner-code-path ${runner_package_directory} ${labels_arg} ${url}",
      creates => "${runner_package_directory}/.credentials",
      require => [
        Exec[extract_runner_package],
        Package['infrahouse-toolkit'],
      ],
    }
  }
}
