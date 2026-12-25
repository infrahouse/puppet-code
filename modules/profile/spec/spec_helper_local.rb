# frozen_string_literal: true

# The facts that a host of any role has. facterdb, at the version the Gemfile pins, has none for Ubuntu 24.04.
#
# @param role [String] The host's Puppet role: the name of its file in Hiera.
# @param environment [String] The host's Puppet environment.
# @return [Hash] The facts.
def host_facts(role, environment: 'production')
  {
    'os' => {
      'name' => 'Ubuntu',
      'family' => 'Debian',
      'architecture' => 'amd64',
      'release' => { 'full' => '24.04', 'major' => '24.04' },
      'distro' => {
        'id' => 'Ubuntu',
        'codename' => 'noble',
        'description' => 'Ubuntu 24.04.3 LTS',
        'release' => { 'full' => '24.04', 'major' => '24.04' },
      },
    },
    'kernel' => 'Linux',
    'networking' => {
      'hostname' => 'ip-10-1-2-3',
      'domain' => 'us-west-1.compute.internal',
      'fqdn' => 'ip-10-1-2-3.us-west-1.compute.internal',
      'ip' => '10.1.2.3',
    },
    'memory' => { 'system' => { 'total_bytes' => 16_542_318_592 } },
    'processors' => { 'count' => 4 },
    'mountpoints' => { '/' => { 'available_bytes' => 40_000_000_000 } },
    'ec2_metadata' => { 'instance-id' => 'i-0123456789abcdef0', 'placement' => { 'region' => 'us-west-1' } },
    'puppet_role' => role,
    'puppet_environment' => environment,
    'ih-puppet' => {
      'debug' => false,
      'root-directory' => '/opt/puppet-code',
      'environmentpath' => '{root_directory}/environments',
      'hiera-config' => '{root_directory}/environments/{environment}/hiera.yaml',
      'module-path' => '{root_directory}/environments/{environment}/modules:{root_directory}/modules',
      'cancel_instance_refresh_on_error' => false,
    },
  }
end

# The facts of a runnerd host.
#
# @param runnerd [Hash] The `runnerd` fact, as terraform-aws-actions-runner's docs/runnerd.md tables it.
# @param environment [String] The host's Puppet environment.
# @param slots_state [String] What slots-state.sh says of the host: missing (a new host), made or shipped. It goes with
#   the facts, though no class reads it there, because rspec-puppet takes a catalogue of the same facts for the same.
# @return [Hash] The facts.
def runnerd_host_facts(runnerd, environment: 'production', slots_state: 'missing')
  host_facts('runnerd_host', environment: environment).merge(
    'runnerd' => runnerd, 'slots_state_in_the_specs' => slots_state,
  )
end

# The keys of the `runnerd` fact that only a host that makes its own slots needs.
SLOT_IMAGE_KEYS = ['slot_disk_gb', 'slot_image_bucket', 'packages', 'apt_repositories', 'prepull_images'].freeze

# The `runnerd` fact of a pool.
#
# @return [Hash] The fact, with every key that docs/runnerd.md tables.
def runnerd_fact
  {
    'github_org_name' => 'infrahouse',
    'github_app_id' => 123_456,
    'github_app_kms_key_arn' => 'arn:aws:kms:us-west-1:123456789012:key/1234abcd-12ab-34cd-56ef-1234567890ab',
    'labels' => ['self-hosted', 'Linux', 'X64', 'installation_id:6f1c0a52', 'noble', 'ci'],
    'slots' => 3,
    'slot_vcpus' => 2,
    'slot_memory_gb' => 4,
    'slot_disk_gb' => 30,
    'slot_image_bucket' => 'example-pool-runnerd',
    'packages' => ['zsh', 'golang'],
    'apt_repositories' => [
      {
        'name' => 'example',
        'url' => 'https://apt.example.com/',
        'suite' => 'noble',
        'components' => ['main', 'extra'],
        'key_url' => 'https://apt.example.com/key.asc',
        'key_fingerprint' => '0123456789ABCDEF0123456789ABCDEF01234567',
      },
    ],
    'prepull_images' => ['postgres:18', 'alpine:3'],
    'termination_hook_name' => 'drain',
    'asg_name' => 'actions-runner-runnerd-AbC123',
    'aws_region' => 'us-west-1',
  }
end

# The facts of a GitHub Actions runner host, as terraform-aws-actions-runner 7.0.0 and later pass them.
#
# @param github_runner [Hash, nil] The `github_runner` fact. nil: the host has no such fact, as from a module that
#   doesn't pass it yet.
# @param environment [String] The host's Puppet environment.
# @return [Hash] The facts.
def github_runner_facts(github_runner = nil, environment: 'production')
  host_facts('gha_runner', environment: environment).merge(
    {
      'labels' => ['aws_region:us-west-1', 'installation_id:6f1c0a52'],
      'registration_token_delivery' => 'ssm',
      'bootstrap_hookname' => 'bootstrap',
      'deregistration_hookname' => 'deregistration',
      'instance_role_name' => 'actions-runner-AbC123',
      'github_runner' => github_runner,
    }.compact,
  )
end

# The service provider a host has. Puppet picks one by what runs as process 1, so where the specs run without systemd
# (a container, a Mac), it would pick another one, which can't mask a unit as profile::puppet_apply does.
RSpec.configure do |config|
  config.before do
    service = Puppet::Type.type(:service)
    allow(service).to receive(:defaultprovider).and_return(service.provider(:systemd))
  end
end

# A runnerd host's slots, which slots-state.sh looks for on the machine that compiles the catalogue: see
# runnerd_host_facts.
RSpec.configure do |config|
  config.before do
    allow(Puppet::Util::Execution).to receive(:execute).and_call_original
    script = %r{/profile/files/runnerd_host/slots-state\.sh\z}
    command = ['/bin/bash', script, 'origin', anything, anything, anything]
    allow(Puppet::Util::Execution).to receive(:execute).with(command, any_args) do
      Puppet::Util::Execution::ProcessOutput.new(facts.fetch('slots_state_in_the_specs'), 0)
    end
  end
end
