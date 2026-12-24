# frozen_string_literal: true

require 'spec_helper'
require 'json'

describe 'profile::github_runner' do
  # What the role includes with it: the init stage and the toolkit are the base profile's.
  let(:pre_condition) { "include 'profile::base'" }
  let(:params) { { url: 'https://github.com/infrahouse', org: 'infrahouse' } }
  let(:facts) { github_runner_facts(github_runner) }

  # The refs of the resources that a class declares.
  def resources_of(class_ref)
    catalogue.resources.select { |resource| catalogue.container_of(resource)&.ref == class_ref }.map(&:ref)
  end

  # The refs of everything that a change of these resources refreshes, in the end: by a `notify` or a `subscribe`, of
  # the resource itself or of a class that contains it, and by what that refreshes in turn.
  def refreshed_by(refs)
    graph = catalogue.to_ral.relationship_graph
    queue = graph.vertices.select { |vertex| refs.include?(vertex.ref) }
    refreshed = []
    until queue.empty?
      edges = graph.adjacent(queue.shift, type: :edges).select { |edge| edge.callback == :refresh }
      new = edges.map(&:target) - refreshed
      refreshed += new
      queue += new
    end
    # A whit stands for a class's start or end in the graph.
    refreshed.map(&:ref).grep_v(%r{\AWhit\[})
  end

  describe 'a host that no log group is passed to' do
    {
      'without the fact' => nil,
      'with only the namespace in the fact' => { 'cloudwatch_namespace' => 'GitHubRunners/System' },
      'with an empty log group in the fact' => { 'cloudwatch_log_group' => '' },
      'with another key in the fact, from a newer module' => { 'drain' => true },
    }.each do |what, fact|
      context what do
        let(:github_runner) { fact }

        it { is_expected.to compile.with_all_deps }

        it 'has nothing of the agent but the class, and that is empty' do
          about = catalogue.resources.map(&:ref).grep(%r{cloudwatch|cwagent|/etc/aws\b}i)
          expect(about).to eq(['Class[Profile::Github_runner::Cloudwatch_agent]'])
          expect(resources_of('Class[Profile::Github_runner::Cloudwatch_agent]')).to eq([])
        end
      end
    end
  end

  describe 'a host that a log group is passed to' do
    let(:github_runner) { { 'cloudwatch_log_group' => '/aws/ec2/actions-runner/ci' } }
    let(:agent_config) { JSON.parse(catalogue.resource('file', '/etc/aws/amazon-cloudwatch-agent.json')[:content]) }

    it { is_expected.to compile.with_all_deps }

    it 'has the agent, running' do
      is_expected.to contain_package('amazon-cloudwatch-agent').with(ensure: 'installed')
      is_expected.to contain_service('amazon-cloudwatch-agent').with(ensure: 'running', enable: true)
    end

    it 'publishes in the default namespace' do
      expect(agent_config['metrics']['namespace']).to eq('GitHubRunners/System')
    end

    context 'with a namespace' do
      let(:github_runner) { super().merge('cloudwatch_namespace' => 'Acme/Runners') }

      it 'publishes in that one' do
        expect(agent_config['metrics']['namespace']).to eq('Acme/Runners')
      end
    end

    it 'publishes each metric for the group too, and keeps the host\'s own' do
      expect(agent_config['metrics']).to include(
        'aggregation_dimensions' => [['AutoScalingGroupName']],
        'append_dimensions' => {
          'InstanceId' => '${aws:InstanceId}',
          'AutoScalingGroupName' => '${aws:AutoScalingGroupName}',
        },
      )
    end

    it 'reads the disk of / every 300 seconds, as DISK_USED_PERCENT' do
      expect(agent_config['metrics']['metrics_collected']['disk']).to include(
        'resources' => ['/'],
        'metrics_collection_interval' => 300,
        'measurement' => include('name' => 'used_percent', 'rename' => 'DISK_USED_PERCENT', 'unit' => 'Percent'),
        'append_dimensions' => { 'environment' => 'rp_env' },
      )
    end

    it 'collects the other metrics of the shared class, but counts no auditd' do
      expect(agent_config['metrics']['metrics_collected'].keys).to contain_exactly(
        'cpu', 'disk', 'diskio', 'mem', 'netstat', 'processes', 'swap'
      )
    end

    it 'ships the logs that the class\'s header names, and no other' do
      logs = agent_config['logs']['logs_collected']['files']['collect_list']
      expect(logs.to_h { |log| [log['log_stream_name'], log['file_path']] }).to eq(
        '{instance_id}/auth/ssh' => '/var/log/auth.log',
        '{instance_id}/system/syslog' => '/var/log/syslog',
        '{instance_id}/system/kernel' => '/var/log/kern.log',
        '{instance_id}/system/packages' => '/var/log/dpkg.log',
        '{instance_id}/cloudwatch/agent' => '/opt/aws/amazon-cloudwatch-agent/logs/amazon-cloudwatch-agent.log',
        '{instance_id}/audit/security' => '/var/log/audit/audit.log',
      )
    end

    it 'ships every log to that log group' do
      logs = agent_config['logs']['logs_collected']['files']['collect_list']
      expect(logs.map { |log| log['log_group_name'] }.uniq).to eq(['/aws/ec2/actions-runner/ci'])
    end

    it 'starts the agent before the runner registers' do
      is_expected.to contain_class('profile::cloudwatch_agent').that_comes_before('Exec[register_runner]')
    end

    describe 'the runner and Docker' do
      let(:agent) { resources_of('Class[Profile::Cloudwatch_agent]') }

      it 'are refreshed by nothing of the agent: a change of it refreshes only itself' do
        expect(refreshed_by(agent)).to contain_exactly(
          'Exec[systemctl-daemon-reload-cloudwatch]', 'Exec[configure-cloudwatch-agent]',
          'Service[amazon-cloudwatch-agent]'
        )
      end

      it 'would show in the check above, if they were' do
        expect(refreshed_by(['File[/tmp/actions-runner-linux/.env]'])).to eq(['Service[actions-runner]'])
      end

      it 'are in no command of the agent' do
        commands = agent.grep(%r{\AExec}).map { |ref| catalogue.resource(ref)[:command] }
        expect(commands.length).to eq(2)
        expect(commands.grep(%r{actions-runner|docker})).to eq([])
      end
    end
  end
end
