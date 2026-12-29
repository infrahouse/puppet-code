# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'support/environment'

describe 'role::runnerd_host' do
  ['production', 'development', 'sandbox'].each do |environment|
    context "in #{environment}" do
      include_context 'with an environment', environment

      let(:facts) { runnerd_host_facts(runnerd_fact, environment: environment) }

      it { is_expected.to compile.with_all_deps }

      it 'has the role in its Hiera data' do
        data = YAML.safe_load(File.read(File.join(directory, 'data/runnerd_host.yaml')))
        expect(data['classes']).to eq(['role::runnerd_host'])
      end

      it 'uses the environment\'s own copy of the profile' do
        copies = [directory, root].map { |parent| File.join(parent, 'modules/profile/manifests/runnerd_host.pp') }
        copy = copies.find { |path| File.exist?(path) }
        file = catalogue.resource('file', '/etc/runnerd/host.json').file
        expect(File.realpath(file)).to eq(File.realpath(copy))
      end

      it 'is the base profile and the runnerd host\'s' do
        is_expected.to contain_class('profile::base')
        is_expected.to contain_class('profile::runnerd_host')
      end

      it 'ships the logs, by the environment\'s own copy of the agent\'s class' do
        copies = [directory, root].map { |parent| File.join(parent, 'modules/profile/manifests/cloudwatch_agent.pp') }
        agent_config = catalogue.resource('file', '/etc/aws/amazon-cloudwatch-agent.json')
        expect(File.realpath(agent_config.file)).to eq(File.realpath(copies.find { |path| File.exist?(path) }))
        expect(JSON.parse(agent_config[:content]).keys).to eq(['agent', 'logs'])
      end

      # As a module of the 8.0.x passes it.
      context 'without a log group in the fact' do
        let(:facts) do
          runnerd = runnerd_fact.reject { |key, _| key == 'cloudwatch_log_group' }
          runnerd_host_facts(runnerd, environment: environment)
        end

        it { is_expected.to compile.with_all_deps }

        it 'has no agent' do
          is_expected.not_to contain_class('profile::cloudwatch_agent')
          is_expected.not_to contain_package('amazon-cloudwatch-agent')
        end
      end

      it 'gives the command the slots\' name that an image with slots has' do
        settings = JSON.parse(catalogue.resource('file', '/etc/runnerd/host.json')[:content])
        expect(settings).to include('slot_host' => 'runnerd', 'runner_prefix' => 'i-0123456789abcdef0')
      end

      it 'keeps ssm-user\'s sudo, the only way in' do
        is_expected.to contain_sudo__conf('ssm-user').with_content('ssm-user ALL=(ALL) NOPASSWD: ALL')
      end

      it 'has no Docker, no runner, no job hooks, no puppet data and no MTA' do
        [
          'profile::docker', 'profile::github_runner', 'profile::github_runner::register',
          'profile::github_runner::service', 'profile::postfix'
        ].each { |name| is_expected.not_to contain_class(name) }
        ['docker-ce', 'docker.io', 'infrahouse-puppet-data', 'postfix'].each do |name|
          is_expected.not_to contain_package(name)
        end
        ['/usr/local/bin/gha_prerun.sh', '/usr/local/bin/gha_postrun.sh'].each do |path|
          is_expected.not_to contain_file(path)
        end
      end
    end
  end
end
