# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'support/environment'

describe 'role::github_runner' do
  site_data = File.expand_path('../fixtures/hiera/gha_runner.yaml', __dir__)

  ['production', 'development', 'sandbox'].each do |environment|
    context "in #{environment}" do
      include_context 'with an environment', environment, site_data: site_data

      # As the runner module passes them today: no github_runner among them.
      let(:facts) { github_runner_facts(environment: environment) }

      it { is_expected.to compile.with_all_deps }

      it 'has the role in its Hiera data' do
        data = YAML.safe_load(File.read(File.join(directory, 'data/gha_runner.yaml')))
        expect(data['classes']).to eq(['role::github_runner'])
      end

      it 'is the base profile and the runner\'s, and has no CloudWatch agent' do
        is_expected.to contain_class('profile::base')
        is_expected.to contain_class('profile::github_runner')
        is_expected.not_to contain_class('profile::cloudwatch_agent')
        is_expected.not_to contain_package('amazon-cloudwatch-agent')
      end

      context 'with a log group in the fact github_runner' do
        let(:facts) do
          github_runner_facts({ 'cloudwatch_log_group' => '/aws/ec2/actions-runner/ci' }, environment: environment)
        end
        let(:agent_config) { catalogue.resource('file', '/etc/aws/amazon-cloudwatch-agent.json') }

        it { is_expected.to compile.with_all_deps }

        it 'uses the environment\'s own copy of the profile' do
          copies = [directory, root].map { |parent| File.join(parent, 'modules/profile/manifests/cloudwatch_agent.pp') }
          expect(File.realpath(agent_config.file)).to eq(File.realpath(copies.find { |path| File.exist?(path) }))
        end

        it 'names the environment in the host\'s series, and aggregates the group\'s without it' do
          metrics = JSON.parse(agent_config[:content])['metrics']
          expect(metrics['aggregation_dimensions']).to eq([['AutoScalingGroupName']])
          expect(metrics['metrics_collected']['disk']).to include('append_dimensions' => { 'environment' => 'rp_env' })
        end
      end
    end
  end
end
