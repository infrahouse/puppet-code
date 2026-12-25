# A runnerd host for profile::runnerd_host to converge: Ubuntu 24.04 with systemd, Puppet, and the stand-ins of bin/ and
# runnerd/. See test_runnerd_host.py.
#
# git, nftables, qemu-utils and infrahouse-toolkit are packages of a repository in the image: apt installs them as it
# does on a host, but what is in them are the stand-ins. The network is needed to build the image, not to run it.
FROM ubuntu:24.04

RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    systemd systemd-sysv dbus tzdata python3 curl gnupg needrestart puppet-agent puppet-module-puppetlabs-stdlib \
  && systemctl mask systemd-resolved.service systemd-networkd.service console-getty.service

COPY bin/ /world/bin/
COPY runnerd/ /world/runnerd/
COPY site.pp /world/site.pp

RUN /world/bin/make-packages \
  && rm -f /etc/apt/sources.list.d/* \
  && echo 'deb [trusted=yes] file:/world/packages ./' > /etc/apt/sources.list \
  && apt-get update \
  && ln -s /world/bin/snap /usr/bin/snap \
  && touch /world/actions /world/questions /world/fail

CMD ["/usr/lib/systemd/systemd"]
