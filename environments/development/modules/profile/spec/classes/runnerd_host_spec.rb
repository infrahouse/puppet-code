# frozen_string_literal: true

require 'spec_helper'
require 'json'

describe 'profile::runnerd_host' do
  # What the role includes with it: the init stage, the toolkit and the AWS CLI are the base profile's.
  let(:pre_condition) { "include 'profile::base'" }
  let(:runnerd) { runnerd_fact }
  # What slots-state.sh says of the host, and the class that makes the slots.
  let(:slots_state) { 'missing' }
  let(:facts) { runnerd_host_facts(runnerd, slots_state: slots_state) }
  let(:steps) { 'profile::runnerd_host::slots' }

  # The fact of a module that doesn't pass the slot image's keys yet.
  let(:older_fact) { runnerd_fact.reject { |key, _| SLOT_IMAGE_KEYS.include?(key) } }

  # The content of a file in the catalog.
  def content_of(path)
    catalogue.resource('file', path)[:content]
  end

  # The stage a resource is in.
  def stage_of(resource)
    resource = catalogue.container_of(resource) until resource.nil? || resource.type == 'Stage'
    resource&.ref
  end

  it { is_expected.to compile.with_all_deps }

  describe 'the config' do
    let(:written) { JSON.parse(content_of('/etc/runnerd/runnerd.json')) }

    # On a host whose image shipped the slots: `cloud_init` is base.yaml, and nothing is said of an image or a disk.
    let(:of_shipped_slots) do
      {
        'org' => 'infrahouse',
        'host' => 'runnerd',
        'runner_prefix' => 'i-0123456789abcdef0',
        'multipass' => '/snap/bin/multipass',
        'slots' => 3,
        'cpus' => 2,
        'memory' => '4G',
        'cloud_init' => '/root/runnerd/base.yaml',
        'labels' => ['self-hosted', 'Linux', 'X64', 'installation_id:6f1c0a52', 'noble', 'ci'],
        'token_command' => [
          '/usr/local/bin/ih-github', 'runner-app-token',
          '--app-id', '123456',
          '--kms-key-arn', 'arn:aws:kms:us-west-1:123456789012:key/1234abcd-12ab-34cd-56ef-1234567890ab',
          '--org', 'infrahouse'
        ],
        'reset' => 'snapshot',
      }
    end
    let(:of_the_slot_image) do
      of_shipped_slots.merge(
        'image' => 'file:///var/snap/multipass/common/slot-cache/slot.qcow2',
        'cloud_init' => '/root/runnerd/slot.yaml',
        'disk' => '30G',
      )
    end

    it 'is root\'s, and readable by all: it holds no secret' do
      is_expected.to contain_file('/etc/runnerd/runnerd.json').with(owner: 'root', group: 'root', mode: '0644')
    end

    ['missing', 'made'].each do |state|
      context "with #{state} slots" do
        let(:slots_state) { state }

        # As lists, for the keys' order: a file that a second run writes in another order is a change.
        it 'holds the fact\'s values, and names the slot image, but not its contents' do
          expect(written.to_a).to eq(of_the_slot_image.to_a)
        end
      end
    end

    context 'on a host whose image shipped the slots' do
      let(:slots_state) { 'shipped' }

      it 'names no slot image, whatever the fact has' do
        expect(written).to eq(of_shipped_slots)
      end

      context 'without the slot image\'s keys' do
        let(:runnerd) { older_fact }

        it { expect(written).to eq(of_shipped_slots) }
      end
    end

    context 'with another pool\'s fact, whose values would break a document joined from strings' do
      let(:runnerd) do
        runnerd_fact.merge(
          'github_org_name' => 'acme", "token_file": "/etc/passwd',
          'github_app_id' => 7,
          'github_app_kms_key_arn' => 'arn:aws:kms:eu-west-1:111122223333:alias/runners',
          'labels' => ['self-hosted', "a \"quoted\" label\\\n"],
          'slots' => 6,
          'slot_vcpus' => 4,
          'slot_memory_gb' => 16,
          'slot_disk_gb' => 100,
        )
      end
      let(:params) { { slot_host: 'pool' } }

      it 'holds that fact\'s values, and no key more' do
        expect(written).to eq(
          'org' => 'acme", "token_file": "/etc/passwd',
          'host' => 'pool',
          'runner_prefix' => 'i-0123456789abcdef0',
          'multipass' => '/snap/bin/multipass',
          'slots' => 6,
          'cpus' => 4,
          'memory' => '16G',
          'image' => 'file:///var/snap/multipass/common/slot-cache/slot.qcow2',
          'cloud_init' => '/root/runnerd/slot.yaml',
          'disk' => '100G',
          'labels' => ['self-hosted', "a \"quoted\" label\\\n"],
          'token_command' => [
            '/usr/local/bin/ih-github', 'runner-app-token',
            '--app-id', '7',
            '--kms-key-arn', 'arn:aws:kms:eu-west-1:111122223333:alias/runners',
            '--org', 'acme", "token_file": "/etc/passwd'
          ],
          'reset' => 'snapshot',
        )
      end
    end
  end

  describe 'the fact' do
    (runnerd_fact.keys - SLOT_IMAGE_KEYS).each do |key|
      context "without #{key}" do
        let(:runnerd) { runnerd_fact.reject { |name, _| name == key } }

        it { is_expected.to compile.and_raise_error(%r{runnerd\.#{key} must be .*, got no such key}) }
      end

      context "with #{key} of a wrong type" do
        let(:runnerd) { runnerd_fact.merge(key => runnerd_fact[key].is_a?(Integer) ? '3' : 3) }

        it { is_expected.to compile.and_raise_error(%r{runnerd\.#{key} must be .*, got }) }
      end
    end

    context 'with two wrong keys' do
      let(:runnerd) { runnerd_fact.merge('slots' => 0, 'labels' => []) }

      it { is_expected.to compile.and_raise_error(%r{runnerd\.labels must be .*; runnerd\.slots must be }) }
    end

    describe 'the slot image\'s keys' do
      SLOT_IMAGE_KEYS.each do |key|
        context "without #{key}" do
          let(:runnerd) { runnerd_fact.reject { |name, _| name == key } }

          it 'says so on a host that has to make its slots' do
            is_expected.to compile.and_raise_error(
              %r{This host makes its own slots, and its fact 'runnerd' has no #{key}\W},
            )
          end
        end

        context "with #{key} of a wrong type" do
          let(:runnerd) { runnerd_fact.merge(key => runnerd_fact[key].is_a?(Integer) ? '3' : 3) }

          it { is_expected.to compile.and_raise_error(%r{runnerd\.#{key} must be .*, got }) }

          context 'on a host whose image shipped the slots' do
            let(:slots_state) { 'shipped' }

            it { is_expected.to compile.with_all_deps }
          end
        end
      end

      context 'with none of them' do
        let(:runnerd) { older_fact }

        it 'names them all' do
          is_expected.to compile.and_raise_error(
            %r{has no slot_disk_gb, no slot_image_bucket, no packages, no apt_repositories, no prepull_images},
          )
        end

        context 'on a host whose image shipped the slots' do
          let(:slots_state) { 'shipped' }

          it { is_expected.to compile.with_all_deps }
        end
      end

      # On a host, Puppet makes an empty string of a null inside a structured fact.
      SLOT_IMAGE_KEYS.product([nil, '']).each do |key, nothing|
        context "with #{key} that is #{nothing.inspect}" do
          let(:runnerd) { runnerd_fact.merge(key => nothing) }

          it { is_expected.to compile.and_raise_error(%r{its fact 'runnerd' has no #{key}\W}) }
        end
      end

      context 'with nothing for the image but base.yaml' do
        let(:runnerd) { runnerd_fact.merge('packages' => [], 'apt_repositories' => [], 'prepull_images' => []) }

        it { is_expected.to compile.with_all_deps }
      end
    end

    context 'when there is none' do
      let(:facts) { super().reject { |name, _| name == 'runnerd' } }

      it { is_expected.to compile.and_raise_error(%r{The fact 'runnerd' must be a Hash, got Undef}) }
    end

    context 'with a key this class doesn\'t know, from a newer module' do
      let(:runnerd) { runnerd_fact.merge('log_group_name' => 'runnerd') }

      it { is_expected.to compile.with_all_deps }
    end
  end

  context 'without an instance ID' do
    let(:facts) { super().reject { |name, _| name == 'ec2_metadata' } }

    it { is_expected.to compile.and_raise_error(%r{The fact 'ec2_metadata' has no instance-id}) }
  end

  # On every host, whatever slots-state.sh said when the catalog was compiled.
  describe 'runnerd\'s start' do
    ['missing', 'made', 'shipped'].each do |state|
      context "with #{state} slots" do
        let(:slots_state) { state }
        let(:runnerd) { runnerd_fact.merge('slots' => 7) }
        let(:params) { { slot_host: 'pool' } }

        it 'is a step that looks for the host\'s slots, unless runnerd is up or the host is terminating' do
          marker = '/var/lib/runnerd-drain/terminating'
          is_expected.to contain_exec('runnerd-host-start').with(
            command: %r{\A/bin/bash \S+/run-step\.sh 240 /bin/bash \S+/start-runnerd\.sh pool 7 #{marker}\z},
            unless: ['/usr/bin/systemctl is-active --quiet runnerd.service', "/usr/bin/test -e #{marker}"],
            onlyif: nil,
            refreshonly: nil,
            logoutput: true,
            timeout: 300,
          )
        end

        # Puppet would start a runnerd that has begun to stop since the step saw it up.
        it 'is nothing that the service does: it is enabled, after the step' do
          is_expected.to contain_service('runnerd.service')
            .with(enable: true, ensure: nil, start: nil).that_requires('Exec[runnerd-host-start]')
        end
      end
    end
  end

  describe 'the services' do
    # Every way a refresh can reach a service: its own `subscribe`, a `notify` of it, or either of a class or a stage
    # that contains it.
    def refreshes_of(service)
      held = [service]
      held << catalogue.container_of(held.last) while catalogue.container_of(held.last)
      refs = held.map(&:ref)
      # Not Array(): a resource is Enumerable, and Array() would take it apart.
      notifiers = catalogue.resources.select { |resource| ([resource[:notify]].flatten.map(&:to_s) & refs).any? }
      (notifiers + held.select { |resource| resource[:subscribe] }).map(&:ref)
    end

    ['missing', 'made', 'shipped'].each do |state|
      context "with #{state} slots" do
        let(:slots_state) { state }

        it 'runnerd-slot-rules.service is enabled and running' do
          is_expected.to contain_service('runnerd-slot-rules.service').with(ensure: 'running', enable: true)
        end

        ['runnerd-slot-rules.service', 'runnerd.service'].each do |unit|
          it "#{unit} is refreshed by nothing" do
            expect(refreshes_of(catalogue.resource('service', unit))).to eq([])
          end
        end

        it 'nothing restarts, stops or starts a unit but the services themselves' do
          execs = catalogue.resources.select { |resource| resource.type == 'Exec' }
          commands = execs.map { |exec| exec[:command].to_s }
          systemctl = commands.grep(%r{systemctl|service }).reject { |command| command.end_with?(' daemon-reload') }
          expect(systemctl.grep(%r{multipass|runnerd})).to eq([])
          expect(commands.grep(%r{start-runnerd}).length).to eq(1)
          expect(commands.grep(%r{snap (restart|stop|start|remove|revert|disable)|multipass (stop|delete)})).to eq([])
        end
      end
    end

    it 'the check above sees a subscribe and a notify where there is one' do
      drain = catalogue.resource('service', 'runnerd-drain.service')
      expect(refreshes_of(drain)).to eq(['Service[runnerd-drain.service]'])
      apt_update = catalogue.resource('exec', 'profile::infrahouse_repo::apt_update')
      expect(refreshes_of(apt_update)).to contain_exactly(
        'Exec[profile::infrahouse_repo::converge]', 'File[/etc/apt/sources.list.d/50-infrahouse.list]'
      )
    end

    ['made', 'shipped'].each do |state|
      context "with #{state} slots" do
        let(:slots_state) { state }

        it 'nothing else in the catalog is about them, about multipassd or about what the steps make' do
          is_expected.not_to contain_class(steps)
          names = %r{multipass|snap |/root/runnerd|slot-image|runnerd(-slot-rules)?\.service(?!\.d/)}
          about = catalogue.resources.select do |resource|
            ['Service', 'Exec', 'Package'].include?(resource.type) &&
              [resource.title, *resource.to_hash.values].join(' ').match?(names)
          end
          expect(about.map(&:ref)).to contain_exactly(
            'Exec[runnerd-host-start]', 'Service[runnerd-slot-rules.service]', 'Service[runnerd.service]'
          )
          expect(catalogue.resources.map(&:ref).grep(%r{runnerd-host-})).to contain_exactly(
            'Exec[runnerd-host-utc]', 'Exec[runnerd-host-start]'
          )
        end

        it 'installs no package for the slots' do
          ['git', 'nftables', 'qemu-utils'].each { |name| is_expected.not_to contain_package(name) }
        end

        it 'leaves what the host has' do
          [
            '/etc/systemd/system/runnerd.service',
            '/etc/systemd/system/runnerd-slot-rules.service',
            '/usr/local/sbin/runnerd-slot-rules',
            '/etc/runnerd/slots.nft',
            '/etc/runnerd/image.json',
            '/var/snap/multipass/common/slot-cache',
            '/root/runnerd',
          ].each { |path| is_expected.not_to contain_file(path) }
        end
      end
    end

    it 'runnerd starts only once everything it starts with is there' do
      [
        'File[/etc/runnerd/runnerd.json]',
        'Package[infrahouse-toolkit]',
        'Service[runnerd-slot-rules.service]',
        'File[/etc/systemd/system/runnerd.service.d/50-runnerd-drain.conf]',
        'Exec[runnerd-drain-daemon-reload]',
        'Service[runnerd-drain.service]',
        'File[/etc/needrestart/conf.d/90-runnerd-host.conf]',
        'Exec[runnerd-host-utc]',
      ].each { |before| is_expected.to contain_exec('runnerd-host-start').that_requires(before) }
    end
  end

  describe 'the drain' do
    let(:marker) { '/var/lib/runnerd-drain/terminating' }

    it 'runs from boot, and starts again whatever ends it' do
      is_expected.to contain_service('runnerd-drain.service').with(ensure: 'running', enable: true)
      expect(content_of('/etc/systemd/system/runnerd-drain.service').lines.map(&:chomp)).to include(
        'EnvironmentFile=/etc/runnerd/drain.env',
        'ExecStart=/usr/local/sbin/runnerd-drain',
        'StateDirectory=runnerd-drain',
        'Restart=on-failure',
        'RemainAfterExit=yes',
        'StartLimitIntervalSec=0',
        'WantedBy=multi-user.target',
      )
    end

    it 'has no order with runnerd: started again in a drain, it would wait for the drain\'s end' do
      unit = content_of('/etc/systemd/system/runnerd-drain.service')
      relations = unit.lines.grep(%r{^(After|Before|Requires|BindsTo|PartOf|Upholds)=})
      expect(relations).to eq(["After=network-online.target\n"])
    end

    it 'has the script, root\'s and executable' do
      is_expected.to contain_file('/usr/local/sbin/runnerd-drain').with(
        owner: 'root', group: 'root', mode: '0755',
        source: 'puppet:///modules/profile/runnerd_host/runnerd-drain.sh'
      )
    end

    it 'has its names in an environment file of root\'s' do
      is_expected.to contain_file('/etc/runnerd/drain.env').with(owner: 'root', group: 'root', mode: '0644')
      expect(content_of('/etc/runnerd/drain.env').lines.map(&:chomp).drop(1)).to eq(
        [
          'AWS_REGION="us-west-1"',
          'ASG_NAME="actions-runner-runnerd-AbC123"',
          'LIFECYCLE_HOOK_NAME="drain"',
          'INSTANCE_ID="i-0123456789abcdef0"',
          "TERMINATING_MARKER=\"#{marker}\"",
        ],
      )
    end

    context 'with a group\'s name that has spaces and quotes' do
      let(:runnerd) { runnerd_fact.merge('asg_name' => 'a "pool" of $HOME \\ `x`') }

      it 'quotes it' do
        expect(content_of('/etc/runnerd/drain.env')).to include(%(\nASG_NAME="a \\"pool\\" of \\$HOME \\\\ \\`x\\`"\n))
      end
    end

    it 'keeps runnerd down once the marker is there' do
      drop_in = '/etc/systemd/system/runnerd.service.d/50-runnerd-drain.conf'
      is_expected.to contain_file(drop_in).that_notifies('Exec[runnerd-drain-daemon-reload]')
      expect(content_of(drop_in).lines.map(&:chomp).last(2)).to eq(['[Unit]', "ConditionPathExists=!#{marker}"])
    end
  end

  describe 'needrestart' do
    let(:drop_in) { File.read(File.expand_path('../../files/runnerd_host/needrestart-90-runnerd-host.conf', __dir__)) }
    let(:code) { drop_in.lines.grep_v(%r{^#}).map(&:chomp) }

    it 'has the role\'s drop-in' do
      is_expected.to contain_file('/etc/needrestart/conf.d/90-runnerd-host.conf')
        .with_source('puppet:///modules/profile/runnerd_host/needrestart-90-runnerd-host.conf')
        .that_requires('Package[needrestart]')
    end

    it 'exempts the three services, by adding keys and nothing else' do
      expect(code).to eq(
        [
          '$nrconf{override_rc}{qr(^runnerd\.service$)} = 0;',
          '$nrconf{override_rc}{qr(^snap\.multipass\.multipassd\.service$)} = 0;',
          '$nrconf{override_rc}{qr(^runnerd-slot-rules\.service$)} = 0;',
        ],
      )
    end
  end

  it 'sets UTC, only on a host in another time zone' do
    is_expected.to contain_exec('runnerd-host-utc').with(
      command: '/usr/bin/timedatectl set-timezone Etc/UTC',
      unless: '/usr/bin/timedatectl show --property=Timezone | /usr/bin/grep -qx Timezone=Etc/UTC',
    )
  end

  it 'removes the second source of the release repository before anything asks apt' do
    source = '/etc/apt/sources.list.d/infrahouse-release.sources'
    is_expected.to contain_class('profile::runnerd_host::release_source').with_stage('init')
    is_expected.to contain_class('apt').with_stage('init')
    is_expected.to contain_file(source).with_ensure('absent').that_comes_before('Exec[apt_update]')

    # Puppet asks apt about every package when it comes to the first one, in whichever stage that is.
    early = catalogue.resources.select { |r| r.type == 'Package' && stage_of(r) == 'Stage[init]' }
    expect(early.map(&:ref)).to include('Package[gnupg]')
    early.each { |package| is_expected.to contain_file(source).that_comes_before(package.ref) }
  end
end
