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
end

{
  'jumphost' => { fact: 'jumphost', processes: ['auditd'] },
  'terraformer' => { fact: 'terraformer', processes: ['auditd'] },
  'openvpn_server' => { fact: 'openvpn', processes: ['auditd', 'openvpn'] },
}.each do |role, expected|
  describe "profile::#{role}::cloudwatch_agent" do
    let(:facts) { host_facts(role).merge(expected[:fact] => { 'cloudwatch_log_group' => 'logs' }) }
    let(:content) { catalogue.resource('file', '/etc/aws/amazon-cloudwatch-agent.json')[:content] }

    it { is_expected.to compile.with_all_deps }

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
