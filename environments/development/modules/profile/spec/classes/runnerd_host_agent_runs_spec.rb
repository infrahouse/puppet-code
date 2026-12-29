# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'open3'
require 'tmpdir'

# What Puppet does with the CloudWatch agent on a runnerd host, run after run. ih-puppet applies every catalog twice and
# returns what the second one does, so a failure that only the first one sees lets the host start.
#
# The runs are Puppet's own, of the catalog's own resources: the agent's config, the three commands around it, the
# service and the call to `ih-github runnerd-host`, with the relationships that the catalog gives them. Their files are
# in a temporary directory, and stand-ins take the place of the agent, of systemd and of the call.
describe 'profile::runnerd_host' do
  let(:pre_condition) { "include 'profile::base'" }
  let(:runnerd) { runnerd_fact }
  let(:facts) { runnerd_host_facts(runnerd) }

  let(:root) { Dir.mktmpdir('cloudwatch-agent') }
  let(:config) { "#{root}/etc/aws/amazon-cloudwatch-agent.json" }

  after(:each) { FileUtils.remove_entry(root) }

  # The refs of the resources that the runs have.
  def part
    [
      'File[/etc/aws/amazon-cloudwatch-agent.json]', 'Exec[configure-cloudwatch-agent]',
      'Service[amazon-cloudwatch-agent]', 'Exec[cloudwatch-agent-up]', 'Exec[runnerd-host]'
    ]
  end

  # Writes a stand-in: it notes its call, then runs the lines.
  def stand_in(path, name, lines)
    file = "#{root}#{path}"
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "#!/bin/sh\necho '#{name}' >> #{root}/calls\n#{lines}\n")
    File.chmod(0o755, file)
    file
  end

  # The state of the stand-ins is a file each: `refuse`, the agent refuses a config; `ends`, it ends after its start;
  # `running`, it runs; `serves`, runnerd does.
  def state?(name)
    File.exist?("#{root}/#{name}")
  end

  def state(name, is_on)
    is_on ? FileUtils.touch("#{root}/#{name}") : FileUtils.rm_f("#{root}/#{name}")
  end

  before(:each) do
    agent = '/opt/aws/amazon-cloudwatch-agent'
    taken = "#{root}#{agent}/etc/amazon-cloudwatch-agent.d"
    FileUtils.mkdir_p([taken, "#{root}/etc/aws"])
    # As the agent's own: it copies the file, checks the copy, and only then gives it its name.
    stand_in("#{agent}/bin/amazon-cloudwatch-agent-ctl", 'configure', <<~SH)
      cp #{config} #{taken}/file_amazon-cloudwatch-agent.json.tmp
      [ ! -e #{root}/refuse ] || exit 1
      mv #{taken}/file_amazon-cloudwatch-agent.json.tmp #{taken}/file_amazon-cloudwatch-agent.json
    SH
    # As systemd's for a Type=simple unit: a start succeeds, whatever becomes of the agent.
    stand_in('/start', 'start', "[ -e #{root}/ends ] || touch #{root}/running")
    stand_in('/restart', 'restart', "[ -e #{root}/ends ] || touch #{root}/running")
    stand_in('/call', 'call', "touch #{root}/serves")
    up = "#{root}/usr/local/bin/cloudwatch-agent-up"
    FileUtils.mkdir_p(File.dirname(up))
    File.write(up, "#!/bin/sh\n[ -e #{root}/running ]\n")
    File.chmod(0o755, up)
  end

  # A parameter of the catalog's, with its paths in the temporary directory.
  def moved(value)
    case value
    when Array then value.map { |item| moved(item) }
    when String then value.gsub(%r{(?<![\w.])/(etc/aws|opt/aws|usr/local/bin)/}, "#{root}/\\1/")
    else value
    end
  end

  # The relationships that the catalog's graph has between these resources, also those by way of another one or a class.
  def edges
    graph = catalogue.to_ral.relationship_graph
    vertices = graph.vertices.select { |vertex| part.include?(vertex.ref) }
    vertices.product(vertices).map { |from, to|
      next if from == to || !graph.path_between(from, to)
      [from.ref, to.ref, refreshed_by([from.ref]).include?(to.ref)]
    }.compact
  end

  # One of the catalog's resources, as the runs have it.
  def resource(ref)
    original = catalogue.resource(ref)
    parameters = original.to_hash.reject do |name, _|
      [:require, :before, :notify, :subscribe, :owner, :group, :alias].include?(name)
    end
    parameters = parameters.transform_values { |value| moved(value) }
    case ref
    when 'Service[amazon-cloudwatch-agent]'
      parameters.merge!(provider: :base, enable: nil, hasrestart: true, hasstatus: true,
                        start: "#{root}/start", restart: "#{root}/restart", status: "[ -e #{root}/running ]")
    when 'Exec[runnerd-host]'
      parameters.merge!(command: "#{root}/call", unless: "/bin/sh -c '[ -e #{root}/serves ]'")
    end
    title = moved(original.title)
    parameters[:path] = title if original.type == 'File'
    Puppet::Resource.new(original.type, title, parameters: parameters.compact)
  end

  # One `puppet apply`.
  #
  # @return [Array] Its detailed exit code, and the stand-ins that it called.
  def run
    FileUtils.rm_f("#{root}/calls")
    catalog = Puppet::Resource::Catalog.new('host', Puppet::Node::Environment.create(:runs, []))
    resources = part.to_h { |ref| [ref, resource(ref)] }
    edges.each do |from, to, refreshes|
      (resources[from][refreshes ? :notify : :before] ||= []) << resources[to].ref
    end
    resources.each_value { |one| catalog.add_resource(one) }
    report = Puppet::Transaction::Report.new
    catalog.to_ral.apply(report: report)
    report.finalize_report
    [report.exit_status, File.exist?("#{root}/calls") ? File.read("#{root}/calls").split : []]
  end

  it 'has these relationships to run by' do
    expect(edges).to include(
      ['File[/etc/aws/amazon-cloudwatch-agent.json]', 'Exec[configure-cloudwatch-agent]', true],
      ['Exec[configure-cloudwatch-agent]', 'Service[amazon-cloudwatch-agent]', true],
      ['Service[amazon-cloudwatch-agent]', 'Exec[cloudwatch-agent-up]', false],
      ['Exec[cloudwatch-agent-up]', 'Exec[runnerd-host]', false],
    )
  end

  it 'configures the agent, starts it and then calls the command, and changes nothing after that' do
    expect(run).to eq([2, ['configure', 'start', 'call']])
    expect(run).to eq([0, []])
  end

  it 'fails every run whose config the agent refuses, before the call, until the agent takes it' do
    state('refuse', true)
    # Twice in the first run: once by itself, and once for the file's change.
    expect(run).to eq([6, ['configure', 'configure']])
    expect(run).to eq([4, ['configure']])

    state('refuse', false)
    expect(run).to eq([2, ['configure', 'start', 'call']])
    expect(run).to eq([0, []])
  end

  it 'fails every run whose agent doesn\'t stay up, before the call, until it does' do
    state('ends', true)
    expect(run).to eq([6, ['configure', 'start']])
    expect(run).to eq([6, ['start']])

    state('ends', false)
    expect(run).to eq([2, ['start', 'call']])
    expect(run).to eq([0, []])
  end

  context 'on a host that serves, with another config' do
    before(:each) do
      taken = "#{root}/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.d/file_amazon-cloudwatch-agent.json"
      [config, taken].each { |file| File.write(file, '{}') }
      state('running', true)
      state('serves', true)
    end

    it 'configures the agent and restarts it, and doesn\'t call the command' do
      expect(run).to eq([2, ['configure', 'restart']])
      expect(run).to eq([0, []])
    end

    it 'leaves the agent running as it was while it refuses the new one, and fails every run' do
      state('refuse', true)
      expect(run).to eq([6, ['configure', 'configure']])
      expect(run).to eq([4, ['configure']])
    end
  end
end

# The script itself, with stand-ins for what it asks.
describe 'cloudwatch-agent-up' do
  let(:script) { File.expand_path('../../files/cloudwatch_agent/cloudwatch-agent-up.sh', __dir__) }
  let(:bin) { Dir.mktmpdir('cloudwatch-agent-up') }

  after(:each) { FileUtils.remove_entry(bin) }

  # Runs the script on a host whose systemctl, ps and journalctl are these shell lines.
  def up(*args, systemctl: 'echo 4242', ps: 'echo "60 amazon-cloudwat"', journalctl: 'echo the reason')
    { 'systemctl' => systemctl, 'ps' => ps, 'journalctl' => journalctl }.each do |name, lines|
      File.write("#{bin}/#{name}", "#!/bin/sh\n#{lines}\n")
      File.chmod(0o755, "#{bin}/#{name}")
    end
    output, status = Open3.capture2e({ 'PATH' => "#{bin}:#{ENV['PATH']}" }, 'bash', script, *args)
    [status.exitstatus, output]
  end

  it 'says yes, and nothing else, for an agent that has run for a while' do
    expect(up).to eq([0, ''])
  end

  it 'asks about the agent\'s unit, and about the process that systemd names' do
    expect(up(systemctl: "[ \"$*\" = 'show amazon-cloudwatch-agent.service --property=MainPID --value' ] && echo 4242",
              ps: "[ \"$*\" = '-o etimes=,comm= -p 4242' ] && echo '     5 amazon-cloudwat'")).to eq([0, ''])
  end

  {
    'no process' => { systemctl: 'echo 0' },
    'no answer from systemd' => { systemctl: 'exit 1' },
    'a process that is gone by then' => { ps: 'exit 1' },
    'an agent that has only just started' => { ps: 'echo "4 amazon-cloudwat"' },
    'the program that translates the config' => { ps: 'echo "60 start-amazon-cl"' },
  }.each do |what, host|
    it "says no, and why, for #{what}" do
      status, output = up(**host)
      expect(status).to eq(1)
      expect(output).to match(%r{\Aamazon-cloudwatch-agent\.service doesn't run, .*\nthe reason\n\z})
    end
  end

  it 'waits, if it is told to, until the agent has run for a while' do
    seconds = "echo x >> #{bin}/asked; echo \"$(($(wc -l < #{bin}/asked) + 3)) amazon-cloudwat\""
    expect(up('30', ps: seconds)).to eq([0, ''])
  end

  it 'waits no longer than it is told to' do
    from = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect(up('2', systemctl: 'echo 0').first).to eq(1)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - from).to be_between(1, 6)
  end
end
