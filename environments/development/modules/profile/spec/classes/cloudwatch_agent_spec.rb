# frozen_string_literal: true

require 'spec_helper'
require 'json'

# The shared class, and what the roles that wrap it make of it. The runner's is in github_runner_spec.rb.
describe 'profile::cloudwatch_agent' do
  let(:facts) { host_facts('base') }
  let(:params) { { cloudwatch_log_group: 'logs', cloudwatch_namespace: 'Test/System' } }
  let(:agent_config) { JSON.parse(catalogue.resource('file', '/etc/aws/amazon-cloudwatch-agent.json')[:content]) }

  context 'with dimensions to aggregate on' do
    let(:params) do
      super().merge(aggregation_dimensions: [['AutoScalingGroupName'], ['InstanceId', 'path'], []])
    end

    it 'writes them as they are' do
      expect(agent_config['metrics']['aggregation_dimensions']).to eq(
        [['AutoScalingGroupName'], ['InstanceId', 'path'], []],
      )
    end
  end

  context 'with a list of dimensions in place of a list of lists' do
    let(:params) { super().merge(aggregation_dimensions: ['AutoScalingGroupName']) }

    it { is_expected.to compile.and_raise_error(%r{parameter 'aggregation_dimensions' index 0 expects an Array}) }
  end

  context 'with no process to count' do
    let(:params) { super().merge(common_procstat: []) }

    it 'has no procstat section' do
      expect(agent_config['metrics']['metrics_collected']).not_to include('procstat')
    end
  end

  context 'without metrics' do
    let(:params) { super().merge(cloudwatch_namespace: false) }

    it 'has no metrics section, and the two others as they are with metrics' do
      expect(agent_config.keys).to eq(['agent', 'logs'])
      expect(agent_config['agent']).to eq(
        'metrics_collection_interval' => 60, 'run_as_user' => 'cwagent', 'buffer_time' => 10_000,
      )
      expect(agent_config['logs']['logs_collected']['files']['collect_list'].length).to eq(6)
    end
  end

  # A role that forgot its namespace would lose its metrics without a word.
  context 'with no word about metrics' do
    let(:params) { super().reject { |name, _| name == :cloudwatch_namespace } }

    it { is_expected.to compile.and_raise_error(%r{expects a value for parameter 'cloudwatch_namespace'}) }
  end

  context 'with a region' do
    let(:params) { super().merge(aws_region: 'us-west-1') }

    it 'names it to the agent' do
      expect(agent_config['agent']).to include('region' => 'us-west-1')
    end
  end

  context 'with common logs of one\'s own' do
    let(:params) do
      super().merge(
        common_logs: [{ 'path' => '/var/log/one.log', 'stream' => 'one' }],
        extra_logs: [{ 'path' => '/var/log/two.log', 'stream' => 'two' }],
      )
    end

    it 'ships those in place of the class\'s, and the extra ones' do
      logs = agent_config['logs']['logs_collected']['files']['collect_list']
      expect(logs.map { |log| [log['file_path'], log['log_stream_name']] }).to eq(
        [['/var/log/one.log', '{instance_id}/one'], ['/var/log/two.log', '{instance_id}/two']],
      )
    end
  end
end

{
  'jumphost' => {
    fact: 'jumphost', processes: ['auditd'],
    digest: '40d4eab988e7ac61892ae2f3ba8e11ea138fe7b94014acf2ce2232f86e70d82c'
  },
  'terraformer' => {
    fact: 'terraformer', processes: ['auditd'],
    digest: '0efeb9a2f5031c6d4d62ee41acff6ad55ed27198c020c4916a64bcd2520c616e'
  },
  'openvpn_server' => {
    fact: 'openvpn', processes: ['auditd', 'openvpn'],
    digest: '19065c6381e57c90a150a4c7456d473e443af13770b60e5a40ad78dee4f86754'
  },
}.each do |role, expected|
  describe "profile::#{role}::cloudwatch_agent" do
    let(:facts) { host_facts(role).merge(expected[:fact] => { 'cloudwatch_log_group' => 'logs' }) }
    let(:content) { catalogue.resource('file', '/etc/aws/amazon-cloudwatch-agent.json')[:content] }

    it { is_expected.to compile.with_all_deps }

    it 'has its config as it was, byte for byte' do
      expect(agent_config_digest).to eq(expected[:digest]), <<~WHY
        The rendered config changed: when this package arrives, the agent restarts on every host of the role. If that is
        what the change is for, put the new digest here: #{agent_config_digest}
      WHY
    end

    # What a role's hosts get beyond the config: a resource more, or a refresh more, reaches them too.
    it 'applies its config only when the file changes, as before' do
      is_expected.to contain_exec('configure-cloudwatch-agent').with(refreshonly: true, unless: nil, loglevel: nil)
      is_expected.not_to contain_exec('cloudwatch-agent-up')
      is_expected.not_to contain_file('/usr/local/bin/cloudwatch-agent-up')
      is_expected.not_to contain_file('/etc/systemd/system/amazon-cloudwatch-agent.service.d/must-run.conf')
      expect(refreshed_by(['Package[amazon-cloudwatch-agent]'])).to eq([])
    end

    it 'aggregates nothing' do
      expect(JSON.parse(content)['metrics']).to include('namespace', 'metrics_collected')
      expect(content).not_to include('aggregation_dimensions')
    end

    it 'counts the processes it counted before' do
      procstat = JSON.parse(content)['metrics']['metrics_collected']['procstat']
      expect(procstat.map { |process| process['pattern'] }).to eq(expected[:processes])
    end
  end
end
