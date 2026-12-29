# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'open3'
require 'tmpdir'

# What `cloudwatch-agent-up` and Puppet do with the CloudWatch agent on a runnerd host, with stand-ins for systemd, the
# agent and the call to `ih-github runnerd-host`. Everything is in a temporary directory.
module AgentStandIns
  SCRIPT = File.expand_path('../../files/cloudwatch_agent/cloudwatch-agent-up.sh', __dir__)
  CONFIG = '/etc/aws/amazon-cloudwatch-agent.json'
  DROP_INS = '/etc/systemd/system/amazon-cloudwatch-agent.service.d'
  CONTROL = '/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl'
  TAKEN = '/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.d/file_amazon-cloudwatch-agent.json'
  UP = '/usr/local/bin/cloudwatch-agent-up'

  # The same text with its paths in the temporary directory.
  def moved(text)
    text.gsub(%r{(?<![\w.])/(etc/aws|etc/systemd/system|opt/aws|usr/local/bin|run|bin/systemctl)\b}, "#{root}/\\1")
  end

  def write(path, text, mode = 0o644)
    FileUtils.mkdir_p(File.dirname("#{root}#{path}"))
    File.write("#{root}#{path}", text)
    File.chmod(mode, "#{root}#{path}")
  end

  # Writes a stand-in. One that is told to `note` leaves its call in the file `calls`.
  def stand_in(path, lines)
    write(path, <<~SH, 0o755)
      #!/bin/sh
      cd #{root}
      note() { echo "$1" >> calls; }
      #{lines}
    SH
  end

  # The state of the stand-ins is a file each. `refuse`: the agent refuses a config. `ends`: it ends after its start.
  # `restart-fails`, `reload-fails`: systemd does nothing, and says so. `pid`: the agent runs. `serves`: runnerd does.
  def state(name, is_on)
    is_on ? FileUtils.touch("#{root}/#{name}") : FileUtils.rm_f("#{root}/#{name}")
  end

  # The number of the agent's process: its how many-th start that was.
  def process
    File.exist?("#{root}/pid") ? File.read("#{root}/pid").to_i : nil
  end

  # The stand-ins that were called since the last time this was asked.
  def calls
    called = File.exist?("#{root}/calls") ? File.read("#{root}/calls").split : []
    FileUtils.rm_f("#{root}/calls")
    called
  end

  # @param limits [Hash] The script's limits in place of its own, in seconds. The script counts the clock's whole
  #   seconds, so a limit is up to a second shorter than it says: 2 is for an example that waits it out, and one that
  #   has to get something done needs 3 or more.
  def set_up(limits = {})
    script = moved(File.read(SCRIPT))
    limits.each { |name, seconds| script.sub!(%r{(?<=^readonly #{name}=)\d+$}, seconds.to_s) || raise(name) }
    write(UP, script, 0o755)
    FileUtils.mkdir_p(["#{root}/run", "#{root}#{DROP_INS}", "#{root}/loaded", File.dirname("#{root}#{TAKEN}")])
    FileUtils.mkdir_p("#{root}#{File.dirname(CONFIG)}")

    # As the agent's own: it copies the file, checks the copy, and only then gives it its name.
    stand_in(CONTROL, <<~SH)
      note configure
      cp .#{CONFIG} .#{TAKEN}.tmp
      [ ! -e refuse ] || { echo 'E! the reason'; exit 1; }
      mv .#{TAKEN}.tmp .#{TAKEN}
    SH
    # As systemd for a Type=simple unit: it knows the drop-ins as of the last daemon-reload, and a start succeeds
    # whatever becomes of the agent.
    stand_in('/bin/systemctl', <<~SH)
      case $1 in
        show)
          echo "MainPID=$(cat pid 2> /dev/null || echo 0)"
          diff -r .#{DROP_INS} loaded > /dev/null && echo NeedDaemonReload=no || echo NeedDaemonReload=yes
          ;;
        is-active) [ -e pid ] ;;
        daemon-reload)
          note reload
          [ ! -e reload-fails ] || exit 1
          rm -r loaded && cp -R .#{DROP_INS} loaded
          ;;
        start | restart)
          note "$1"
          [ ! -e "$1-fails" ] || exit 1
          rm -f pid
          echo >> starts
          cat loaded/*.conf | sed -n 's/^ExecStartPre=-//p' | sh
          [ -e ends ] || [ ! -e .#{TAKEN} ] || grep -c '' starts > pid
          ;;
      esac
    SH
    stand_in('/bin/ps', "echo '     60 amazon-cloudwat'")
    stand_in('/bin/journalctl', 'echo the journal')
    stand_in('/bin/call', "note call\ntouch serves")
  end

  def path
    "#{root}/bin:/usr/bin:/bin"
  end
end

# The runs are Puppet's own, of the catalog's own resources with the relationships that the catalog gives them.
# ih-puppet applies every catalog twice and returns what the second one does, so a failure that only the first one sees
# lets the host start.
describe 'profile::runnerd_host' do
  include AgentStandIns

  let(:pre_condition) { "include 'profile::base'" }
  let(:facts) { runnerd_host_facts(runnerd_fact) }
  let(:root) { Dir.mktmpdir('cloudwatch-agent') }

  before(:each) { set_up }
  after(:each) { FileUtils.remove_entry(root) }

  # The refs of the resources that the runs have.
  def part
    [
      "File[#{AgentStandIns::DROP_INS}/groups.conf]", "File[#{AgentStandIns::DROP_INS}/must-run.conf]",
      'Exec[systemctl-daemon-reload-cloudwatch]', "File[#{AgentStandIns::CONFIG}]", 'Exec[configure-cloudwatch-agent]',
      'Service[amazon-cloudwatch-agent]', 'Exec[cloudwatch-agent-up]', 'Exec[runnerd-host]'
    ]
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
    parameters = parameters.transform_values { |value| value.is_a?(String) ? moved(value) : value }
    title = moved(original.title)
    case original.type
    when 'File' then parameters[:path] = title
    when 'Exec' then parameters[:path] = path
    when 'Service'
      systemctl = "#{root}/bin/systemctl"
      parameters.merge!(provider: :base, enable: nil, hasrestart: true, hasstatus: true, start: "#{systemctl} start",
                        restart: "#{systemctl} restart", status: "#{systemctl} is-active")
    end
    if ref == 'Exec[runnerd-host]'
      parameters.merge!(command: "#{root}/bin/call", unless: "/bin/sh -c '[ -e #{root}/serves ]'")
    end
    Puppet::Resource.new(original.type, title, parameters: parameters.compact)
  end

  # One `puppet apply`.
  #
  # Puppet gives the directories that it makes for itself to root if it takes itself for root, and the spec helper has
  # it do so. These runs are real, and the user may be any.
  #
  # @return [Array] Its detailed exit code, and the stand-ins that it called.
  def run
    allow(Puppet.features).to receive(:root?).and_return(Process.uid.zero?)
    catalog = Puppet::Resource::Catalog.new('host', Puppet::Node::Environment.create(:runs, []))
    resources = part.to_h { |ref| [ref, resource(ref)] }
    edges.each do |from, to, refreshes|
      (resources[from][refreshes ? :notify : :before] ||= []) << resources[to].ref
    end
    resources.each_value { |one| catalog.add_resource(one) }
    report = Puppet::Transaction::Report.new
    catalog.to_ral.apply(report: report)
    report.finalize_report
    [report.exit_status, calls]
  end

  it 'has these relationships to run by' do
    expect(edges).to include(
      ["File[#{AgentStandIns::DROP_INS}/must-run.conf]", 'Exec[systemctl-daemon-reload-cloudwatch]', true],
      ["File[#{AgentStandIns::CONFIG}]", 'Exec[configure-cloudwatch-agent]', true],
      ['Exec[configure-cloudwatch-agent]', 'Service[amazon-cloudwatch-agent]', true],
      ['Service[amazon-cloudwatch-agent]', 'Exec[cloudwatch-agent-up]', false],
      ['Exec[cloudwatch-agent-up]', 'Exec[runnerd-host]', false],
    )
  end

  context 'on a new host' do
    it 'configures the agent, starts it once and then calls the command, and changes nothing after that' do
      expect(run).to eq([2, ['reload', 'configure', 'start', 'call']])
      expect(run).to eq([0, []])
    end

    it 'fails every run whose config the agent refuses, before the call, until the agent takes it' do
      state('refuse', true)
      expect(run).to eq([6, ['reload', 'configure']])
      2.times { expect(run).to eq([6, ['start', 'reload', 'configure']]) }

      state('refuse', false)
      expect(run).to eq([2, ['start', 'reload', 'configure', 'restart', 'call']])
      expect(run).to eq([0, []])
    end

    it 'fails every run whose agent doesn\'t stay up, before the call, until it does' do
      set_up('apply_limit' => 2)
      state('ends', true)
      expect(run).to eq([6, ['reload', 'configure', 'start']])
      expect(run).to eq([6, ['start']])

      state('ends', false)
      expect(run).to eq([2, ['start', 'call']])
      expect(run).to eq([0, []])
    end

    it 'fails every run whose systemd doesn\'t read the drop-ins, before the call, until it does' do
      state('reload-fails', true)
      expect(run).to eq([6, ['reload', 'configure']])
      expect(run).to eq([6, ['start', 'reload']])

      state('reload-fails', false)
      expect(run).to eq([2, ['reload', 'configure', 'restart', 'call']])
      expect(run).to eq([0, []])
    end
  end

  context 'on a host that serves' do
    before(:each) do
      run
      calls
      # As if the host had had another config until now: in the file, in the agent's copy and in the process.
      write(AgentStandIns::CONFIG, '{}')
      write(AgentStandIns::TAKEN, '{}')
      Open3.capture2e("#{root}/bin/systemctl", 'restart', 'amazon-cloudwatch-agent')
      calls
    end

    it 'has the agent take a new config and restarts it, and doesn\'t call the command' do
      before = process
      expect(run).to eq([2, ['configure', 'restart']])
      expect(process).to be > before
      expect(run).to eq([0, []])
    end

    it 'leaves the agent running as it was while it refuses the new config, and fails every run' do
      before = process
      state('refuse', true)
      expect(run).to eq([6, ['configure']])
      2.times { expect(run).to eq([4, ['reload', 'configure']]) }
      expect(process).to eq(before)
    end

    it 'fails every run that can\'t restart the agent, until the agent runs with the new config' do
      before = process
      state('restart-fails', true)
      expect(run).to eq([6, ['configure', 'restart']])
      2.times { expect(run).to eq([4, ['reload', 'configure', 'restart']]) }
      expect(process).to eq(before)

      state('restart-fails', false)
      expect(run).to eq([2, ['reload', 'configure', 'restart']])
      expect(process).to be > before
      expect(run).to eq([0, []])
    end

    it 'restarts the agent after a run that was cut off once the agent had taken the config' do
      before = process
      config = moved(catalogue.resource('file', AgentStandIns::CONFIG)[:content])
      write(AgentStandIns::CONFIG, config, 0o640)
      write(AgentStandIns::TAKEN, config)
      expect(run).to eq([2, ['reload', 'configure', 'restart']])
      expect(process).to be > before
      expect(run).to eq([0, []])
    end
  end
end

# The script by itself.
describe 'cloudwatch-agent-up' do
  include AgentStandIns

  let(:root) { Dir.mktmpdir('cloudwatch-agent-up') }
  let(:limits) { {} }

  # A host whose agent runs with its config.
  before(:each) do
    skip 'needs timeout, of GNU coreutils' unless system('command -v timeout > /dev/null')

    set_up(limits)
    write(AgentStandIns::CONFIG, '{}')
    write(AgentStandIns::TAKEN, '{}')
    write("#{AgentStandIns::DROP_INS}/must-run.conf", moved("[Service]\nExecStartPre=-#{AgentStandIns::UP} record\n"))
    ['daemon-reload', 'restart'].each { |command| Open3.capture2e("#{root}/bin/systemctl", command) }
    calls
  end

  after(:each) { FileUtils.remove_entry(root) }

  # Runs the script.
  #
  # @return [Array] Its exit code, what it printed, and how long it took in seconds.
  def up(*args)
    from = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    output, status = Open3.capture2e({ 'PATH' => path }, "#{root}#{AgentStandIns::UP}", *args)
    [status.exitstatus, output, Process.clock_gettime(Process::CLOCK_MONOTONIC) - from]
  end

  describe 'check' do
    it 'says yes, and nothing else, for an agent that has run for a while with what is there now' do
      expect(up('check')[0, 2]).to eq([0, ''])
      expect(calls).to eq([])
    end

    it 'asks about the agent\'s unit, and about the process that systemd names' do
      stand_in('/bin/systemctl', <<~SH)
        [ "$*" = 'show amazon-cloudwatch-agent.service --property=MainPID,NeedDaemonReload' ] || exit 1
        echo NeedDaemonReload=no
        echo MainPID=42
      SH
      stand_in('/bin/ps', "[ \"$*\" = '-o etimes=,comm= -p 42' ] && echo '      5 amazon-cloudwat'")
      expect(up('check')[0, 2]).to eq([0, ''])
    end

    {
      'no process' => ->(host) { host.write('/pid', '0') },
      'a process that is gone by then' => ->(host) { host.stand_in('/bin/ps', 'exit 1') },
      'an agent that has only just started' => ->(host) { host.stand_in('/bin/ps', 'echo 4 amazon-cloudwat') },
      'the program that translates the config' => ->(host) { host.stand_in('/bin/ps', 'echo 60 start-amazon-cl') },
      'no answer from systemd' => ->(host) { host.stand_in('/bin/systemctl', 'exit 1') },
      'an agent that was started with another config' => ->(host) { host.write(AgentStandIns::CONFIG, '{"a": 1}') },
      'an agent that has another config for its next start' => ->(host) { host.write(AgentStandIns::TAKEN, '{}{}') },
      'an agent whose start nobody noted' => ->(host) { host.write('/run/cloudwatch-agent-started-with', '') },
      'a drop-in that systemd hasn\'t read' => ->(host) { host.write("#{AgentStandIns::DROP_INS}/n.conf", '') },
    }.each do |what, change|
      it "says no, and changes nothing, for #{what}" do
        change.call(self)
        expect(up('check').first).to eq(1)
        expect(calls).to eq([])
      end
    end

    it 'takes an answer that is slow but comes in time' do
      stand_in('/bin/ps', "sleep 1\necho 60 amazon-cloudwat")
      expect(up('check').first).to eq(0)
    end

    it 'says no for an agent that wasn\'t restarted for a drop-in that systemd has read' do
      write("#{AgentStandIns::DROP_INS}/new.conf", "[Service]\n")
      Open3.capture2e("#{root}/bin/systemctl", 'daemon-reload')
      expect(up('check').first).to eq(1)
    end
  end

  describe 'apply' do
    it 'waits until the agent has run for a while, and doesn\'t restart it' do
      stand_in('/bin/ps', "echo >> asked; echo \"$(($(grep -c '' asked) + 3)) amazon-cloudwat\"")
      expect(up('apply')[0, 2]).to eq([0, ''])
      expect(calls).to eq([])
    end

    context 'when it fails' do
      let(:limits) { { 'apply_limit' => 3 } }

      {
        'the agent refuses the config' => ['refuse', "E! the reason\nThe agent didn't take /etc/aws/", 2],
        'systemd doesn\'t read its units' => ['reload-fails', 'systemd didn\'t read its units again', 1],
        'the agent can\'t be restarted' => ['restart-fails', 'The agent didn\'t restart', 3],
        'the agent ends' => ['ends', 'The agent doesn\'t stay up', 3],
      }.each do |what, (name, reason, steps)|
        it "says why, if #{what}" do
          write(AgentStandIns::CONFIG, '{"a": 1}')
          state(name, true)
          status, output, = up('apply')
          expect(status).to eq(1)
          expect(output.gsub(root, '')).to match(%r{\A#{reason}.*\. The end of the journal of .*:\nthe journal\n\z})
          expect(calls).to eq(['reload', 'configure', 'restart'].first(steps))
        end
      end
    end
  end

  # One that ignores a SIGTERM too: the launch hook's time goes on.
  describe 'with a command that doesn\'t come back' do
    let(:limits) { { 'check_limit' => 2, 'apply_limit' => 2, 'why_limit' => 1 } }
    let(:stuck) { "trap '' TERM\nsleep 20 & wait\nsleep 20" }

    # At most: the limit and a second until the SIGKILL, for apply the same again for the journal, and one to spare.
    { 'check' => 2 + 1 + 1, 'apply' => 2 + 1 + 1 + 1 + 1 }.each do |command, most|
      ['systemctl', 'ps'].each do |name|
        it "#{command} fails in time if #{name} is stuck" do
          stand_in("/bin/#{name}", stuck)
          stand_in('/bin/journalctl', stuck)
          status, _, seconds = up(command)
          expect(status).to eq(1)
          expect(seconds).to be < most
        end
      end
    end

    it 'has limits of its own that make 10 seconds for check and 40 for apply' do
      limits = File.read(AgentStandIns::SCRIPT).scan(%r{^readonly (\w+)_limit=(\d+)$}).to_h.transform_values(&:to_i)
      expect(limits['check'] + 1 + 1).to be <= 10
      expect(limits['apply'] + 1 + limits['why'] + 1 + 1).to be <= 40
    end
  end

  it 'refuses anything else' do
    expect(up('start').first).to eq(2)
    expect(up.first).to eq(2)
  end
end
