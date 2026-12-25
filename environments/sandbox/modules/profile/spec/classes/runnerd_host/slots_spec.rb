# frozen_string_literal: true

require 'spec_helper'
require 'json'

# The steps of a new runnerd host, with the class that declares them: they are ordered with its resources.
describe 'profile::runnerd_host' do
  let(:pre_condition) { "include 'profile::base'" }
  let(:runnerd) { runnerd_fact }
  let(:facts) { runnerd_host_facts(runnerd, slots_state: 'missing') }
  let(:commit) { '57a05bfbfdfde142319d59779e9e8a861e66c764' }
  let(:image) { '/var/snap/multipass/common/slot-cache/slot.qcow2' }

  # The resources of the class with the steps, and not of the types it includes.
  def of_the_steps
    catalogue.resources.select do |resource|
      catalogue.container_of(resource)&.ref == 'Class[Profile::Runnerd_host::Slots]'
    end
  end

  def exec(title)
    catalogue.resource('exec', title)
  end

  # What run-step.sh is told to run: the seconds, then the command.
  def run_by(step)
    step[:command][%r{\A/bin/bash \S+/profile/files/runnerd_host/run-step\.sh (.*)\z}m, 1]
  end

  it { is_expected.to compile.with_all_deps }

  # runnerd's README, "Setup: Linux" and "The slot image", in its order.
  order = [
    'Service[runnerd-drain.service]',
    'Exec[runnerd-host-snapd]',
    'Exec[runnerd-host-multipass]',
    'Exec[runnerd-host-multipass-hold]',
    'Exec[runnerd-host-multipassd]',
    'File[/etc/needrestart/conf.d/90-runnerd-host.conf]',
    ['Package[git]', 'Package[nftables]', 'Package[qemu-utils]'],
    'Exec[runnerd-host-clone]',
    'Exec[runnerd-host-checkout]',
    [
      'File[/etc/runnerd/slots.nft]',
      'File[/etc/runnerd/slots-bridge-name.nft]',
      'File[/etc/runnerd/slots-bridge-ports.nft]',
      'File[/usr/local/sbin/runnerd-slot-rules]',
      'File[/etc/systemd/system/runnerd-slot-rules.service]',
      'File[/etc/systemd/system/runnerd.service]',
    ],
    'Exec[runnerd-host-units]',
    'Service[runnerd-slot-rules.service]',
    'Exec[runnerd-host-names]',
    ['File[/etc/runnerd/image.json]', 'File[/var/snap/multipass/common/slot-cache]'],
    'Exec[runnerd-host-image]',
    'File[/etc/runnerd/runnerd.json]',
    'Exec[runnerd-host-slots]',
    'Exec[runnerd-host-slots-confirmed]',
    'Service[runnerd.service]',
  ].map { |refs| [refs].flatten }

  describe 'the order' do
    order.each_cons(2) do |earlier, later|
      it "#{earlier.join(', ')}, then #{later.join(', ')}" do
        earlier.product(later).each do |before, after|
          type, title = after.match(%r{\A(\w+)\[(.*)\]\z}).captures
          is_expected.to public_send("contain_#{type.downcase}", title).that_requires(before)
        end
      end
    end

    it 'has every step of the class' do
      expect(of_the_steps.map(&:ref) - order.flatten).to eq(['File[/var/lib/runnerd-host]'])
      is_expected.to contain_file('/var/lib/runnerd-host').that_comes_before('Exec[runnerd-host-names]')
    end

    it 'has the toolkit before the image' do
      is_expected.to contain_exec('runnerd-host-image').that_requires('Package[infrahouse-toolkit]')
    end
  end

  describe 'the steps' do
    # Of each one: the command, the guard, and the seconds that the command may take.
    {
      'runnerd-host-snapd' => [
        '300 /usr/bin/snap wait system seed.loaded',
        { unless: '/usr/bin/snap get system seed.loaded | /usr/bin/grep -qx true' },
        300,
      ],
      'runnerd-host-multipass' => [
        '900 /usr/bin/snap install multipass',
        { unless: '/usr/bin/snap list multipass | /usr/bin/grep -q ^multipass' },
        900,
      ],
      'runnerd-host-multipass-hold' => [
        '60 /usr/bin/snap refresh --hold multipass',
        { unless: '/usr/bin/snap list multipass | /usr/bin/grep -qw held' },
        60,
      ],
      'runnerd-host-clone' => [
        '300 /usr/bin/git clone --quiet https://github.com/infrahouse/runnerd.git /root/runnerd',
        { creates: '/root/runnerd/.git' },
        300,
      ],
      'runnerd-host-names' => [
        '600 /root/runnerd/linux/runnerd-check-names && ' \
          '/usr/bin/readlink /snap/multipass/current > /var/lib/runnerd-host/names-checked-for-multipass',
        {
          unless: '/usr/bin/readlink /snap/multipass/current | ' \
                  '/usr/bin/cmp --silent - /var/lib/runnerd-host/names-checked-for-multipass',
        },
        600,
      ],
      'runnerd-host-image' => [
        '5400 /usr/local/bin/ih-github runner-slot-image ' \
          '--bucket example-pool-runnerd --region us-west-1 --config /etc/runnerd/image.json ' \
          '--output /var/snap/multipass/common/slot-cache/slot.qcow2 --timeout 900',
        {
          unless: ['/etc/runnerd/image.json', '/root/runnerd/base.yaml', '/root/runnerd/runnerd.py'].map { |input|
            "/usr/bin/test /var/snap/multipass/common/slot-cache/slot.qcow2 -nt #{input}"
          }.join(' && '),
        },
        # The wait, the image's ID, the build's own bound, and 15 minutes for the transfer.
        900 + 60 + 3540 + 900,
      ],
    }.each do |title, (command, guard, seconds)|
      it "#{title}: its command, its guard and its time" do
        is_expected.to contain_exec(title).with(timeout: seconds + 60, **guard)
        expect(run_by(exec(title))).to eq(command)
      end
    end

    it 'runnerd-host-multipassd waits for a daemon that is there to stay' do
      step = exec('runnerd-host-multipassd')
      script = %r{/bin/bash \S+/profile/files/runnerd_host/multipassd-answers\.sh }
      expect(run_by(step)).to match(%r{\A360 #{script}300\z})
      expect(step[:unless]).to match(%r{\A#{script}0\z})
      expect(step[:timeout]).to eq(420)
    end

    it 'runnerd-host-checkout checks out the commit, and that it did' do
      check = "/usr/bin/git -C /root/runnerd rev-parse HEAD | /usr/bin/grep -x #{commit}"
      is_expected.to contain_exec('runnerd-host-checkout').with(unless: check, timeout: 120)
      expect(run_by(exec('runnerd-host-checkout'))).to eq(
        "60 /usr/bin/git -C /root/runnerd checkout --quiet --detach #{commit} && " \
        "{ #{check} || { echo '/root/runnerd is not at #{commit} after its checkout'; exit 1; }; }",
      )
    end

    it 'runnerd-host-units reloads systemd while it doesn\'t know the units as they are' do
      is_expected.to contain_exec('runnerd-host-units').with(
        onlyif: '/usr/bin/systemctl show --property=LoadState,NeedDaemonReload ' \
                'runnerd-slot-rules.service runnerd.service | ' \
                "/usr/bin/grep -qvxE 'LoadState=loaded|NeedDaemonReload=no|'",
        refreshonly: nil,
        timeout: 120,
      )
      expect(run_by(exec('runnerd-host-units'))).to eq('60 /usr/bin/systemctl daemon-reload')
    end

    # runnerd bounds its build at 2040 s.
    it 'runnerd-host-slots makes every slot anew, unless the host has them all' do
      step = exec('runnerd-host-slots')
      expect(run_by(step)).to eq(
        '2100 /usr/bin/python3 /root/runnerd/runnerd.py build --force --config /etc/runnerd/runnerd.json',
      )
      script = %r{\A/bin/bash \S+/profile/files/runnerd_host/slots-state\.sh}
      expect(step[:onlyif]).to match(%r{#{script} origin runnerd 3 #{image} \| /usr/bin/grep -qx missing\z})
      expect(step[:timeout]).to eq(2160)
    end

    it 'has a guard on each, more time than its command may take, a home, and its output in the log' do
      steps = of_the_steps.select { |resource| resource.type == 'Exec' }
      expect(steps.length).to eq(10)
      steps.each do |step|
        guards = [:unless, :onlyif, :creates].count { |guard| step[guard] }
        expect([step.ref, guards]).to eq([step.ref, 1])
        expect([step.ref, step[:timeout] - run_by(step).to_i]).to eq([step.ref, 60])
        expect(step[:environment]).to eq(['HOME=/root'])
        expect(step[:logoutput]).to be(true)
      end
    end

    it 'tells nothing to refresh, and listens to nothing' do
      of_the_steps.each do |resource|
        expect([resource.ref, resource[:notify], resource[:subscribe]]).to eq([resource.ref, nil, nil])
      end
    end

    it 'has the image\'s directory, which Multipass\'s daemon reads' do
      is_expected.to contain_file('/var/snap/multipass/common/slot-cache')
        .with(ensure: 'directory', owner: 'root', group: 'root', mode: '0755')
    end

    ['git', 'nftables', 'qemu-utils'].each do |name|
      it { is_expected.to contain_package(name).with_ensure('installed') }
    end

    {
      '/etc/runnerd/slots.nft' => '0644',
      '/etc/runnerd/slots-bridge-name.nft' => '0644',
      '/etc/runnerd/slots-bridge-ports.nft' => '0644',
      '/usr/local/sbin/runnerd-slot-rules' => '0755',
      '/etc/systemd/system/runnerd-slot-rules.service' => '0644',
      '/etc/systemd/system/runnerd.service' => '0644',
    }.each do |path, mode|
      it "installs #{path} from the clone" do
        source = "/root/runnerd/linux/#{File.basename(path)}"
        is_expected.to contain_file(path)
          .with(ensure: 'file', owner: 'root', group: 'root', mode: mode, source: source)
      end
    end
  end

  describe 'the slot image\'s config' do
    let(:written) { JSON.parse(catalogue.resource('file', '/etc/runnerd/image.json')[:content]) }

    it 'is root\'s, and readable by all: it holds no secret' do
      is_expected.to contain_file('/etc/runnerd/image.json').with(owner: 'root', group: 'root', mode: '0644')
    end

    it 'has the pool\'s disk and contents, base.yaml, one slot, and no image' do
      expect(written).to eq(
        'org' => 'infrahouse',
        'host' => 'runnerd',
        'multipass' => '/snap/bin/multipass',
        'slots' => 1,
        'cpus' => 4,
        'memory' => '8G',
        'disk' => '30G',
        'cloud_init' => '/root/runnerd/base.yaml',
        'labels' => ['self-hosted', 'Linux', 'X64', 'installation_id:6f1c0a52', 'noble', 'ci'],
        'token_command' => [
          '/usr/local/bin/ih-github', 'runner-app-token',
          '--app-id', '123456',
          '--kms-key-arn', 'arn:aws:kms:us-west-1:123456789012:key/1234abcd-12ab-34cd-56ef-1234567890ab',
          '--org', 'infrahouse'
        ],
        'apt_repositories' => runnerd_fact['apt_repositories'],
        'packages' => ['zsh', 'golang'],
        'prepull_images' => ['postgres:18', 'alpine:3'],
      )
    end

    # What runnerd's slot-image-id covers, of the config. Each context has a catalog of its own.
    describe 'what decides the image\'s ID' do
      let(:of_the_id) do
        written.slice('image', 'disk', 'cloud_init', 'packages', 'apt_repositories', 'prepull_images')
      end
      let(:of_the_pool) do
        {
          'disk' => '30G',
          'cloud_init' => '/root/runnerd/base.yaml',
          'packages' => ['zsh', 'golang'],
          'apt_repositories' => runnerd_fact['apt_repositories'],
          'prepull_images' => ['postgres:18', 'alpine:3'],
        }
      end

      it { expect(of_the_id).to eq(of_the_pool) }

      context 'on a host of another type' do
        let(:facts) { super().merge('processors' => { 'count' => 96 }) }

        it { expect(of_the_id).to eq(of_the_pool) }
      end

      { 'slots' => 12, 'slot_vcpus' => 8, 'slot_memory_gb' => 32, 'labels' => ['x'] }.each do |key, value|
        context "with another #{key}" do
          let(:runnerd) { runnerd_fact.merge(key => value) }

          it { expect(of_the_id).to eq(of_the_pool) }
        end
      end

      context 'with another disk' do
        let(:runnerd) { runnerd_fact.merge('slot_disk_gb' => 77) }

        it { expect(of_the_id).to eq(of_the_pool.merge('disk' => '77G')) }
      end

      {
        'packages' => ['golang', 'zsh'],
        'prepull_images' => ['alpine:3', 'postgres:18'],
        'apt_repositories' => [],
      }.each do |key, value|
        context "with other #{key}, or in another order" do
          let(:runnerd) { runnerd_fact.merge(key => value) }

          it { expect(of_the_id).to eq(of_the_pool.merge(key => value)) }
        end
      end
    end

    # A host has the memory for its slots, none of which exists when the image is built, and its own vCPUs.
    [
      { count: 4, slots: 3, memory: 4, expected: [4, '8G'] },
      { count: 2, slots: 1, memory: 4, expected: [2, '4G'] },
      { count: 96, slots: 24, memory: 16, expected: [4, '8G'] },
      { count: 1, slots: 3, memory: 1, expected: [1, '3G'] },
    ].each do |host|
      context "on a host of #{host[:count]} vCPUs with #{host[:slots]} slots of #{host[:memory]} GB" do
        let(:runnerd) { runnerd_fact.merge('slots' => host[:slots], 'slot_memory_gb' => host[:memory]) }
        let(:facts) { super().merge('processors' => { 'count' => host[:count] }) }

        it { expect(written.values_at('cpus', 'memory')).to eq(host[:expected]) }
      end
    end
  end

  context 'with another commit of runnerd' do
    let(:params) { { runnerd_commit: '0123456789abcdef0123456789abcdef01234567' } }

    it 'checks that one out' do
      expect(exec('runnerd-host-checkout')[:command]).to include(' checkout --quiet --detach 0123456789abcdef')
      expect(exec('runnerd-host-checkout')[:unless]).to end_with(' -x 0123456789abcdef0123456789abcdef01234567')
    end
  end

  ['main', '57a05bf', '57A05BFBFDFDE142319D59779E9E8A861E66C764'].each do |pin|
    context "with #{pin} for a commit" do
      let(:params) { { runnerd_commit: pin } }

      it { is_expected.to compile.and_raise_error(%r{runnerd_commit}) }
    end
  end

  context 'when slots-state.sh says something else' do
    let(:facts) { runnerd_host_facts(runnerd, slots_state: 'missing or not') }

    it { is_expected.to compile.and_raise_error(%r{must say missing, made or shipped, got 'missing or not'}) }
  end
end
