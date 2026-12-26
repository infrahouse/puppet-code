# profile::runnerd_host as a host's role has it, with as much of the base profile as its resources name. The base
# profile itself needs the network.
stage { 'init': before => Stage['main'] }

class stand_in_for_apt {
  package { 'gnupg': ensure => installed }
  exec { 'apt_update': command => '/usr/bin/apt-get update', refreshonly => true }
}
class { 'stand_in_for_apt': stage => init }

class { 'profile::packages': packages => {} }
package { 'infrahouse-toolkit': ensure => installed }

include 'profile::runnerd_host'

# What a test has happen after Puppet has looked whether runnerd needs a start, and before its next resource.
exec { 'after-the-start':
  command => '/bin/bash -c ". /world/bin/lib.sh; happens after-the-start"',
  onlyif  => '/usr/bin/test -e /world/after-the-start',
  require => Exec['runnerd-host-start'],
  before  => Service['runnerd.service'],
}
