# frozen_string_literal: true

require 'digest'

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
# @return [Hash] The facts.
def runnerd_host_facts(runnerd, environment: 'production')
  host_facts('runnerd_host', environment: environment).merge('runnerd' => runnerd)
end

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
    'termination_hook_name' => 'drain',
    'asg_name' => 'actions-runner-runnerd-AbC123',
    'aws_region' => 'us-west-1',
    'cloudwatch_log_group' => '/runnerd/actions-runner-runnerd-AbC123',
  }.merge(slot_image_fact)
end

# The keys of the `runnerd` fact that only a host that makes its slots needs. A module older than them doesn't pass
# them.
#
# @return [Hash] The keys and their values.
def slot_image_fact
  {
    'slot_disk_gb' => 30,
    'slot_image_bucket' => 'example-pool-runnerd',
    'packages' => ['golang', 'skeema'],
    'apt_repositories' => [
      {
        'name' => 'example',
        'url' => 'https://apt.example.com',
        'suite' => 'noble',
        'components' => ['main'],
        'key_url' => 'https://apt.example.com/key.asc',
        'key_fingerprint' => '0123456789ABCDEF0123456789ABCDEF01234567',
      },
    ],
    'prepull_images' => ['postgres:18'],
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

# The refs of the resources that a class declares.
#
# @param class_ref [String] The class, as `Class[Profile::Base]`.
# @return [Array<String>] The refs.
def resources_of(class_ref)
  catalogue.resources.select { |resource| catalogue.container_of(resource)&.ref == class_ref }.map(&:ref)
end

# The refs of everything that a change of these resources refreshes, in the end: by a `notify` or a `subscribe`, of the
# resource itself or of a class that contains it, and by what that refreshes in turn.
#
# @param refs [Array<String>] The refs of the resources that change.
# @return [Array<String>] The refs of what is refreshed.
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

# The SHA-256 of the CloudWatch agent's config, as the catalog renders it.
#
# @return [String] The digest, in hex.
def agent_config_digest
  Digest::SHA256.hexdigest(catalogue.resource('file', '/etc/aws/amazon-cloudwatch-agent.json')[:content])
end

# The service provider a host has. Puppet picks one by what runs as process 1, so where the specs run without systemd
# (a container, a Mac), it would pick another one, which can't mask a unit as profile::puppet_apply does.
RSpec.configure do |config|
  config.before do
    service = Puppet::Type.type(:service)
    allow(service).to receive(:defaultprovider).and_return(service.provider(:systemd))
  end
end
