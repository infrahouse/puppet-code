# @summary: Leave one source for InfraHouse's release repository on a runnerd host.
#
# profile::infrahouse_repo writes 50-infrahouse.list for the repository, with its own `signed-by`. runnerd's README
# (Setup: Linux, step 5) writes infrahouse-release.sources for the same URI and suite with another `Signed-By`. apt
# refuses to read any source at all while the two are there: "Conflicting values set for option Signed-By".
#
# Declared with `stage => init`, because apt has to work from that stage on: profile::repos declares the class apt
# there, and everything else comes after it. In the stage, the file goes before the first thing that asks apt anything:
#
#   - Package['gnupg'], the class apt's own. At the first package it comes to, Puppet's provider asks apt about them
#     all. If that fails, the run skips every package, and whatever needs one.
#   - Exec['apt_update'], which doesn't come after that package by itself.
#
# Not before Class['apt'] as a whole: the class has the directory the file is in, which comes before the file.
class profile::runnerd_host::release_source () {

  file { '/etc/apt/sources.list.d/infrahouse-release.sources':
    ensure => absent,
    before => [
      Package['gnupg'],
      Exec['apt_update'],
    ],
  }
}
