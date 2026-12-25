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
