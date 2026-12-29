# frozen_string_literal: true

require 'spec_helper'
require 'json'

describe 'profile::runnerd_host' do
  # What the role includes with it: the init stage, the toolkit and the AWS CLI are the base profile's.
  let(:pre_condition) { "include 'profile::base'" }
  let(:runnerd) { runnerd_fact }
  let(:facts) { runnerd_host_facts(runnerd) }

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

  describe 'the settings of the command' do
    let(:settings) { '/etc/runnerd/host.json' }
    let(:written) { JSON.parse(content_of(settings)) }

    # What Puppet adds to the fact.
    def puppets_own
      {
        'slot_host' => 'runnerd',
        'runner_prefix' => 'i-0123456789abcdef0',
        'runnerd_commit' => '57a05bfbfdfde142319d59779e9e8a861e66c764',
        'terminating_marker' => '/var/lib/runnerd-drain/terminating',
      }
    end

    it 'are root\'s, and readable by all: they hold no secret' do
      is_expected.to contain_file('/etc/runnerd').with(ensure: 'directory', owner: 'root', group: 'root', mode: '0755')
      is_expected.to contain_file(settings).with(ensure: 'file', owner: 'root', group: 'root', mode: '0644')
    end

    it 'are the fact as the host has it, and Puppet\'s four' do
      expect(written).to eq(runnerd_fact.merge(puppets_own))
    end

    it 'have the twelve keys that every host needs, and the five of one that makes its slots' do
      expect(written.keys).to include(
        'github_org_name', 'github_app_id', 'github_app_kms_key_arn', 'labels', 'slots', 'slot_vcpus',
        'slot_memory_gb', 'aws_region', 'slot_host', 'runner_prefix', 'runnerd_commit', 'terminating_marker',
        'slot_disk_gb', 'slot_image_bucket', 'packages', 'apt_repositories', 'prepull_images'
      )
    end

    context 'with the fact of an older module, without the five keys' do
      let(:runnerd) { runnerd_fact.reject { |key, _| slot_image_fact.key?(key) } }

      it 'don\'t have them either' do
        expect(written).to eq(runnerd.merge(puppets_own))
        expect(written.keys & slot_image_fact.keys).to eq([])
      end
    end

    # Of a null inside a structured fact, Puppet makes an empty string on a host. The command takes both for a missing
    # key, and says so.
    [nil, ''].each do |null|
      context "with #{null.inspect} for a key" do
        let(:runnerd) { runnerd_fact.merge('slot_image_bucket' => null, 'slots' => null) }

        it 'pass it on' do
          expect(written).to eq(runnerd.merge(puppets_own))
        end
      end
    end

    context 'with keys that nobody knows, from a newer module' do
      let(:runnerd) do
        runnerd_fact.merge('log_group_name' => 'runnerd', 'nested' => { 'list' => [1, { 'a' => true }] })
      end

      it 'pass them on' do
        expect(written).to eq(runnerd.merge(puppets_own))
      end
    end

    context 'with a fact that has Puppet\'s own keys' do
      let(:runnerd) { runnerd_fact.merge(puppets_own.transform_values { 'the fact\'s' }) }

      it 'have Puppet\'s values' do
        expect(written).to eq(runnerd_fact.merge(puppets_own))
      end
    end

    context 'with values that would break a document joined from strings' do
      let(:runnerd) do
        runnerd_fact.merge(
          'github_org_name' => 'acme", "slots": "7',
          'labels' => ['self-hosted', "a \"quoted\" label\\\n"],
        )
      end

      it 'have them as they are' do
        expect(written).to eq(runnerd.merge(puppets_own))
      end
    end

    context 'with a slot_host and a runnerd_commit of one\'s own' do
      let(:params) { { slot_host: 'pool', runnerd_commit: 'fc2ca1f7502582847c373848f38952b5480262a1' } }

      it 'have those' do
        expect(written).to include(
          'slot_host' => 'pool', 'runnerd_commit' => 'fc2ca1f7502582847c373848f38952b5480262a1'
        )
      end
    end

    it 'name the marker that the drain makes, and that keeps runnerd down' do
      marker = written['terminating_marker']
      expect(content_of('/etc/runnerd/drain.env').lines.last).to eq("TERMINATING_MARKER=\"#{marker}\"\n")
      drop_in = content_of('/etc/systemd/system/runnerd.service.d/50-runnerd-drain.conf')
      expect(drop_in.lines.last.chomp).to eq("ConditionPathExists=!#{marker}")
    end
  end

  ['main', '57a05bf', '57A05BFBFDFDE142319D59779E9E8A861E66C764', "#{'0' * 40}\n"].each do |commit|
    context "with #{commit.inspect} for runnerd's commit" do
      let(:params) { { runnerd_commit: commit } }

      it { is_expected.to compile.and_raise_error(%r{parameter 'runnerd_commit' expects a match}) }
    end
  end

  # What the drain and the logs' agent need is Puppet's to check. The rest of the fact is the command's, and only the
  # command's: one mistake never gets two messages.
  describe 'the fact' do
    drains = ['aws_region', 'asg_name', 'termination_hook_name']

    drains.each do |key|
      context "without #{key}" do
        let(:runnerd) { runnerd_fact.reject { |name, _| name == key } }

        it { is_expected.to compile.and_raise_error(%r{The fact 'runnerd' is wrong: it has no #{key}(?!;)}) }
      end

      [nil, ''].each do |null|
        context "with #{null.inspect} for #{key}" do
          let(:runnerd) { runnerd_fact.merge(key => null) }

          it { is_expected.to compile.and_raise_error(%r{The fact 'runnerd' is wrong: it has no #{key}(?!;)}) }
        end
      end

      context "with a number for #{key}" do
        let(:runnerd) { runnerd_fact.merge(key => 3) }

        it { is_expected.to compile.and_raise_error(%r{is wrong: #{key} must be a string, got Integer(?!;)}) }
      end
    end

    # Not taken for a host without a log group: the pool asked for logs, and nobody would see that there are none.
    [3, true, ['/runnerd/a'], { 'name' => '/runnerd/a' }].each do |wrong|
      context "with #{wrong.inspect} for cloudwatch_log_group" do
        let(:runnerd) { runnerd_fact.merge('cloudwatch_log_group' => wrong) }

        it do
          is_expected.to compile.and_raise_error(
            %r{The fact 'runnerd' is wrong: cloudwatch_log_group must be a string, got (Integer|Boolean|Array|Hash)},
          )
        end
      end
    end

    context 'with two wrong keys' do
      let(:runnerd) { runnerd_fact.merge('asg_name' => ['a'], 'termination_hook_name' => '') }

      it 'names both' do
        is_expected.to compile.and_raise_error(
          %r{is wrong: asg_name must be a string, got Array\[String\]; it has no termination_hook_name}
        )
      end
    end

    (runnerd_fact.keys - drains - ['cloudwatch_log_group']).each do |key|
      [{}, { key => nil }, { key => '' }, { key => { 'wrong' => 'type' } }].each do |instead|
        context "with #{instead.empty? ? 'no such key' : instead[key].inspect} for #{key}" do
          let(:runnerd) { runnerd_fact.reject { |name, _| name == key }.merge(instead) }

          it 'leaves that to the command' do
            is_expected.to compile.with_all_deps
            is_expected.to contain_exec('runnerd-host')
          end
        end
      end
    end

    context 'when there is none' do
      let(:facts) { runnerd_host_facts(runnerd).reject { |name, _| name == 'runnerd' } }

      it { is_expected.to compile.and_raise_error(%r{The fact 'runnerd' must be a Hash, got Undef}) }
    end

    context 'when it is no Hash' do
      let(:runnerd) { 'a string' }

      it { is_expected.to compile.and_raise_error(%r{The fact 'runnerd' must be a Hash, got String}) }
    end
  end

  context 'without an instance ID' do
    let(:facts) { runnerd_host_facts(runnerd).reject { |name, _| name == 'ec2_metadata' } }

    it { is_expected.to compile.and_raise_error(%r{The fact 'ec2_metadata' has no instance-id}) }
  end

  describe 'the call of the command' do
    let(:call) { catalogue.resource('exec', 'runnerd-host') }

    # Every way a refresh can reach a resource: its own `subscribe`, a `notify` of it, or either of a class or a stage
    # that contains it.
    def refreshes_of(resource)
      held = [resource]
      held << catalogue.container_of(held.last) while catalogue.container_of(held.last)
      refs = held.map(&:ref)
      # Not Array(): a resource is Enumerable, and Array() would take it apart.
      notifiers = catalogue.resources.select { |other| ([other[:notify]].flatten.map(&:to_s) & refs).any? }
      (notifiers + held.select { |holder| holder[:subscribe] }).map(&:ref)
    end

    it 'is by its full path, and without a shell' do
      expect(call[:command]).to eq(
        [
          '/usr/local/bin/ih-github', 'runnerd-host', '--settings', '/etc/runnerd/host.json', '--image-timeout', '900'
        ],
      )
      [:provider, :path, :cwd, :environment, :user, :returns, :tries, :onlyif, :creates].each do |other|
        expect(call[other]).to be_nil, "#{other} is #{call[other].inspect}"
      end
    end

    it 'has a limit above the longest run of the command' do
      # The command's page: 11670 s with this --image-timeout, and a minute more if its last step waits for dpkg.
      expect(call[:timeout]).to be > 11_670 + 60
    end

    it 'has what the command prints in Puppet\'s log, whatever comes of it' do
      expect(call[:logoutput]).to be true
    end

    # Cron runs `ih-puppet --quiet`, which drops Puppet's stdout. Puppet prints warnings and errors to stderr.
    it 'prints that where a run from cron keeps it' do
      expect(call[:loglevel].to_s).to eq('warning')
    end

    it 'is skipped only if systemd says that runnerd is up, and that its unit is enabled' do
      ask = '/usr/bin/timeout 30 /usr/bin/systemctl'
      expect(call[:unless]).to eq(
        "#{ask} is-active --quiet runnerd.service && #{ask} is-enabled --quiet runnerd.service",
      )
    end

    it 'is refreshed by nothing' do
      expect(refreshes_of(call)).to eq([])
      expect(call[:refreshonly]).to be_nil
      expect(call[:notify]).to be_nil
    end

    it 'the check above sees a subscribe and a notify where there is one' do
      drain = catalogue.resource('service', 'runnerd-drain.service')
      expect(refreshes_of(drain)).to eq(['Service[runnerd-drain.service]'])
      apt_update = catalogue.resource('exec', 'profile::infrahouse_repo::apt_update')
      expect(refreshes_of(apt_update)).to contain_exactly(
        'Exec[profile::infrahouse_repo::converge]', 'File[/etc/apt/sources.list.d/50-infrahouse.list]'
      )
    end

    it 'comes only once everything is there that runnerd starts with' do
      [
        'Package[infrahouse-toolkit]',
        'File[/etc/runnerd/host.json]',
        'File[/etc/systemd/system/runnerd.service.d/50-runnerd-drain.conf]',
        'Exec[runnerd-drain-daemon-reload]',
        'Service[runnerd-drain.service]',
        'File[/etc/needrestart/conf.d/90-runnerd-host.conf]',
        'Exec[runnerd-host-utc]',
      ].each { |before| is_expected.to contain_exec('runnerd-host').that_requires(before) }
    end

    it 'nothing else in the catalog is about Multipass, runnerd\'s unit, the rules\' unit or the slots' do
      names = %r{multipass|snap |nft|runnerd(-slot-rules)?\.service(?!\.d/)|runnerd-\d}
      about = catalogue.resources.select do |resource|
        ['Service', 'Exec', 'Package'].include?(resource.type) &&
          [resource.title, *resource.to_hash.values].join(' ').match?(names)
      end
      expect(about.map(&:ref)).to eq(['Exec[runnerd-host]'])
    end

    it 'has no service resource beside it for what the command starts' do
      ['runnerd.service', 'runnerd', 'runnerd-slot-rules.service', 'runnerd-slot-rules',
       'snap.multipass.multipassd.service', 'snap.multipass.multipassd'].each do |unit|
        is_expected.not_to contain_service(unit)
      end
    end

    it 'leaves the files of the command to the command' do
      [
        '/etc/runnerd/runnerd.json',
        '/etc/runnerd/image.json',
        '/etc/runnerd/slots.nft',
        '/etc/systemd/system/runnerd.service',
        '/etc/systemd/system/runnerd-slot-rules.service',
        '/usr/local/sbin/runnerd-slot-rules',
        '/root/runnerd',
        '/var/lib/runnerd-host',
        '/var/lib/runnerd-host.start',
      ].each { |path| is_expected.not_to contain_file(path) }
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

  describe 'the logs' do
    # What a host has of the agent, whatever kind of resource it is.
    let(:about_the_agent) { catalogue.resources.map(&:ref).grep(%r{cloudwatch|cwagent|/etc/aws\b}i) }

    # nil: a null inside a structured fact, of which Puppet makes an empty string on a host.
    { 'no log group' => {}, 'a null' => { 'cloudwatch_log_group' => nil },
      'an empty string' => { 'cloudwatch_log_group' => '' } }.each do |what, key|
      context "with #{what} in the fact" do
        let(:runnerd) { runnerd_fact.reject { |name, _| name == 'cloudwatch_log_group' }.merge(key) }

        it { is_expected.to compile.with_all_deps }

        it 'stay on the host: it has nothing of the agent' do
          expect(about_the_agent).to eq([])
        end
      end
    end

    context 'with a log group in the fact' do
      let(:content) { content_of('/etc/aws/amazon-cloudwatch-agent.json') }
      let(:agent_config) { JSON.parse(content) }
      let(:group) { '/runnerd/actions-runner-runnerd-AbC123' }
      let(:agent) { resources_of('Class[Profile::Cloudwatch_agent]') }

      it 'are shipped by the agent, which runs and starts at boot' do
        is_expected.to contain_package('amazon-cloudwatch-agent').with_ensure('installed')
        is_expected.to contain_service('amazon-cloudwatch-agent').with(ensure: 'running', enable: true)
      end

      # The whole config: a section more, metrics or a retention, and the agent makes calls that the host's role can't.
      it 'are these files, to these streams of the group' do
        streams = {
          '/var/log/cloud-init-output.log' => 'bootstrap/output',
          '/var/log/syslog' => 'system/syslog',
          '/var/log/auth.log' => 'auth/ssh',
          '/var/log/dpkg.log' => 'system/packages',
          '/opt/aws/amazon-cloudwatch-agent/logs/amazon-cloudwatch-agent.log' => 'cloudwatch/agent',
        }
        files = streams.map do |path, stream|
          {
            'file_path' => path,
            'log_group_name' => group,
            'log_stream_name' => "{instance_id}/#{stream}",
            'timezone' => 'UTC',
          }
        end
        expect(agent_config).to eq(
          'agent' => {
            'region' => 'us-west-1',
            'metrics_collection_interval' => 60,
            'run_as_user' => 'cwagent',
            'buffer_time' => 10_000,
          },
          'logs' => {
            'logs_collected' => { 'files' => { 'collect_list' => files } },
            'log_stream_name' => '{instance_id}/default',
          },
        )
      end

      it 'come with no metric and no retention: the host\'s role may set neither' do
        expect(content).not_to match(%r{"metrics"|"metrics_collected"|retention_in_days|aws:AutoScalingGroupName})
      end

      it 'are read by the agent before the command is called' do
        ['Package[amazon-cloudwatch-agent]', 'File[/etc/aws/amazon-cloudwatch-agent.json]',
         'Exec[configure-cloudwatch-agent]', 'Service[amazon-cloudwatch-agent]',
         'Exec[cloudwatch-agent-up]'].each do |before|
          is_expected.to contain_exec('runnerd-host').that_requires(before)
        end
      end

      # Each by itself: a check that starts from all of them passes as long as one still restarts the agent.
      # refreshed_by() sees what the catalog's graph has, so also what a class or a stage passes on.
      {
        'its config' => ['File[/etc/aws/amazon-cloudwatch-agent.json]', ['Exec[configure-cloudwatch-agent]']],
        'its unit\'s drop-in' => ['File[/etc/systemd/system/amazon-cloudwatch-agent.service.d/groups.conf]',
                                  ['Exec[systemctl-daemon-reload-cloudwatch]']],
        'its package' => ['Package[amazon-cloudwatch-agent]', []],
        'its unit\'s other drop-in' => ['File[/etc/systemd/system/amazon-cloudwatch-agent.service.d/must-run.conf]',
                                        ['Exec[systemctl-daemon-reload-cloudwatch]']],
      }.each do |what, (changed, on_the_way)|
        it "restart the agent, and nothing else, for a change of #{what}" do
          expect(agent).to include(changed)
          expect(refreshed_by([changed])).to match_array(on_the_way + ['Service[amazon-cloudwatch-agent]'])
        end
      end

      it 'restart nothing else, whatever of the agent changes' do
        expect(refreshed_by(agent)).to contain_exactly(
          'Exec[systemctl-daemon-reload-cloudwatch]', 'Exec[configure-cloudwatch-agent]',
          'Service[amazon-cloudwatch-agent]'
        )
      end

      # They go into the config as they are, between quotes.
      {
        'a quote in the log group' => ['cloudwatch_log_group', '/runnerd/a"b'],
        'a backslash in the log group' => ['cloudwatch_log_group', '/runnerd/a\\b'],
        'a newline after the log group' => ['cloudwatch_log_group', "/runnerd/a\n"],
        'a quote in the region' => ['aws_region', 'us-west-1"'],
        'a newline after the region' => ['aws_region', "us-west-1\n"],
      }.each do |what, (key, value)|
        context "and #{what}" do
          let(:runnerd) { runnerd_fact.merge(key => value) }

          it { is_expected.to compile.and_raise_error(%r{parameter '#{key}' expects a match for Pattern}) }
        end
      end

      it 'would show in the check above, if they did' do
        expect(refreshed_by(['File[/etc/runnerd/drain.env]'])).to eq(['Service[runnerd-drain.service]'])
      end

      it 'have no command that names runnerd, its rules or Multipass' do
        commands = agent.grep(%r{\AExec}).map { |ref| catalogue.resource(ref)[:command] }
        expect(commands.length).to eq(3)
        expect(commands.grep(%r{runnerd|multipass})).to eq([])
      end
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
