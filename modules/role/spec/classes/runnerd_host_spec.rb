# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'tmpdir'

# The role as a host compiles it: each environment's site.pp, Hiera and module path, as ih-puppet passes them.
describe 'role::runnerd_host' do
  root = File.expand_path('../../../..', __dir__)
  fixtures = File.join(root, 'modules/role/spec/fixtures/modules')

  ['production', 'development', 'sandbox'].each do |environment|
    context "in #{environment}" do
      directory = File.join(root, 'environments', environment)

      # The environment's modules, the shared ones, then the fixtures. The first two go by links, because the fixtures
      # are under modules/role: Puppet refuses a class of the module apt in a file that lies in the module role. The
      # links live as long as the context: rspec-puppet keeps a catalogue for the next example with the same facts.
      before(:all) do
        @links = Dir.mktmpdir
        paths = [directory, root].map.with_index do |parent, index|
          File.join(@links, index.to_s).tap { |link| File.symlink(File.join(parent, 'modules'), link) }
        end
        @module_path = [*paths.select { |path| File.directory?(path) }, fixtures].join(':')
      end

      after(:all) { FileUtils.remove_entry(@links) }

      # rspec-puppet reads the module path from its configuration only, not from a `let`.
      around do |example|
        before = RSpec.configuration.module_path
        RSpec.configuration.module_path = @module_path
        example.run
      ensure
        RSpec.configuration.module_path = before
      end

      let(:hiera_config) { File.join(directory, 'hiera.yaml') }
      # The role comes from the environment's Hiera, by site.pp, and not from this describe.
      let(:pre_condition) { File.read(File.join(directory, 'manifests/site.pp')) }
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

      it 'names the slots as the image does' do
        config = JSON.parse(catalogue.resource('file', '/etc/runnerd/runnerd.json')[:content])
        expect(config).to include('host' => 'runnerd', 'runner_prefix' => 'i-0123456789abcdef0')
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
