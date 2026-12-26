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
        file = catalogue.resource('file', '/etc/runnerd/runnerd.json').file
        expect(File.realpath(file)).to eq(File.realpath(copy))
      end

      it 'is the base profile and the runnerd host\'s' do
        is_expected.to contain_class('profile::base')
        is_expected.to contain_class('profile::runnerd_host')
      end

      it 'names the slots as an image that ships them does' do
        config = JSON.parse(catalogue.resource('file', '/etc/runnerd/runnerd.json')[:content])
        expect(config).to include('host' => 'runnerd', 'runner_prefix' => 'i-0123456789abcdef0')
      end

      it 'makes a new host\'s slots, by the environment\'s own copy of the steps' do
        is_expected.to contain_class('profile::runnerd_host::slots')
        copies = [directory, root].map { |parent| File.join(parent, 'modules/profile') }
        copy = File.realpath(copies.find { |path| File.exist?(path) })
        steps = catalogue.resource('exec', 'runnerd-host-slots')
        expect(File.realpath(steps.file)).to eq(File.join(copy, 'manifests/runnerd_host/slots.pp'))
        script = steps[:onlyif][%r{\A/bin/bash (\S+)}, 1]
        expect(File.realpath(script)).to eq(File.join(copy, 'files/runnerd_host/slots-state.sh'))
      end

      ['made', 'shipped'].each do |state|
        context "with #{state} slots" do
          let(:facts) { runnerd_host_facts(runnerd_fact, environment: environment, slots_state: state) }

          it { is_expected.to compile.with_all_deps }
          it { is_expected.not_to contain_class('profile::runnerd_host::slots') }
        end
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
