# @summary: registers the runner.
#
# @param token_delivery
#   How the registration token reaches the instance (SEC-46, slice 3).
#   'ssm': the registration Lambda delivers it encrypted over SSM, and
#   gha-register-runner decrypts it and registers; the instance role has no
#   access to the token. 'secret': the token is in the Secrets Manager secret
#   $token_secret, which the instance role reads and then deletes; this is how
#   terraform-aws-actions-runner 6.1.0 and older deliver it.
class profile::github_runner::register (
  $runner_labels,
  $runner_package_directory,
  $token_secret,
  $org,
  $url,
  $user,
  Enum['ssm', 'secret'] $token_delivery = 'secret',
) {

  $hostname = $facts['networking']['hostname']
  $instance_id = $facts['ec2_metadata']['instance-id']
  $all_labels = $runner_labels + ["instance_id:${instance_id}"] + $facts['labels']

  if $token_delivery == 'ssm' {
    $register_script = '/usr/local/sbin/gha-register-runner'
    $labels_csv = join($all_labels.filter |$label| { $label }, ',')

    file { $register_script:
      ensure => file,
      source => 'puppet:///modules/profile/github_runner/gha-register-runner.sh',
      owner  => 'root',
      group  => 'root',
      mode   => '0700',
    }

    # Runs as root, since only root can read the delivered key and ciphertext;
    # the script runs config.sh as $user. The command line holds no token. The
    # script waits up to 300 seconds for the delivery, inside this timeout and
    # inside the bootstrap lifecycle hook's 1200 seconds.
    exec { 'register_runner':
      path    => '/usr/bin:/usr/sbin:/bin:/sbin',
      cwd     => $runner_package_directory,
      command => "${register_script} --runner-dir ${runner_package_directory} --user ${user} \
--url ${url} --labels ${labels_csv} --wait 300",
      creates => "${runner_package_directory}/.credentials",
      timeout => 420,
      require => [
        Exec[extract_runner_package],
        File[$register_script],
      ],
    }
  }
  else {
    $labels = $all_labels.map |$label| {
      if $label { "--label ${label}" }
      else { '' }
    }
    $labels_arg = join($labels, ' ')

    exec { 'register_runner':
      user    => $user,
      path    => "/usr/bin:/usr/local/bin:${runner_package_directory}",
      cwd     => $runner_package_directory,
      command => "ih-github runner --registration-token-secret ${token_secret} --org ${org} register \
--actions-runner-code-path ${runner_package_directory} ${url} ${labels_arg}",
      creates => "${runner_package_directory}/.credentials",
      require => [
        Exec[extract_runner_package]
      ],
      notify  => Exec['delete_registration_token'],
    }

    exec { 'delete_registration_token':
      user        => $user,
      path        => '/usr/bin:/usr/local/bin',
      command     => "aws secretsmanager delete-secret --secret-id ${token_secret} --force-delete-without-recovery",
      refreshonly => true,
    }
  }
}
