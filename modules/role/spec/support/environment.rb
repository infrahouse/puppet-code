# frozen_string_literal: true

require 'tmpdir'

# A role as a host compiles it: the environment's site.pp, Hiera and module path, as ih-puppet passes them.
#
# It gives the examples `root`, the repository, and `directory`, the environment's own. `site_data` is a Hiera file for
# what a site sets and this repository doesn't have. It comes last, so what the environment sets itself stays.
RSpec.shared_context 'with an environment' do |environment, site_data: nil|
  root = File.expand_path('../../../..', __dir__)
  directory = File.join(root, 'environments', environment)
  fixtures = File.join(root, 'modules/role/spec/fixtures/modules')

  # The environment's modules, the shared ones, then the fixtures. The first two go by links, because the fixtures
  # are under modules/role: Puppet refuses a class of the module apt in a file that lies in the module role. The
  # links live as long as the context: rspec-puppet keeps a catalogue for the next example with the same facts.
  before(:all) do
    @links = Dir.mktmpdir
    paths = [directory, root].map.with_index do |parent, index|
      File.join(@links, index.to_s).tap { |link| File.symlink(File.join(parent, 'modules'), link) }
    end
    @module_path = [*paths.select { |path| File.directory?(path) }, fixtures].join(':')

    @hiera_config = File.join(directory, 'hiera.yaml')
    if site_data
      hiera = YAML.safe_load(File.read(@hiera_config))
      # The copy lies elsewhere, and a datadir is relative to the file.
      defaults = { 'data_hash' => 'yaml_data', 'datadir' => 'data' }.merge(hiera['defaults'] || {})
      hiera['defaults'] = defaults.merge('datadir' => File.expand_path(defaults['datadir'], directory))
      hiera['hierarchy'] << { 'name' => 'Site data', 'path' => site_data }
      @hiera_config = File.join(@links, 'hiera.yaml')
      File.write(@hiera_config, YAML.dump(hiera))
    end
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

  let(:root) { root }
  let(:directory) { directory }
  let(:hiera_config) { @hiera_config }
  # The role comes from the environment's Hiera, by site.pp, and not from this describe.
  let(:pre_condition) { File.read(File.join(directory, 'manifests/site.pp')) }
end
