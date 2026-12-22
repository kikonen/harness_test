# frozen_string_literal: true

require 'spec_helper'
require 'tool_manifest'
require 'tool_registry'
require 'tool'
require 'job'
require 'harness_error'

ManifestProbe = Class.new(Tool) do
  def initialize(name, logger: Logger.new(File::NULL))
    super(name:, description: "the #{name} tool", parameters: {}, logger:)
  end

  def execute(args)
    args
  end
end

RSpec.describe ToolManifest do
  def registry_with(*names)
    flat = names.flatten
    ToolRegistry.new.tap { |r| flat.each { |n| r.register(ManifestProbe.new(n)) } }
  end

  # Point the module at a file this example controls.
  def with_manifest_file(path)
    ToolManifest.file = path
    ToolManifest.instance_variable_set(:@manifests, nil)
  end

  after do
    ToolManifest.file = nil
    ToolManifest.instance_variable_set(:@manifests, nil)
  end

  def temp_manifest(name)
    path = File.join(Dir.tmpdir, "harness-manifest-#{name}-#{Process.pid}.yml")
    @path = path
    path
  end

  # The shipped file IS the tool policy, so it is tested against the real kinds.
  describe 'the shipped config/tool_manifests.yml' do
    it 'names every job kind' do
      expect(Job::KINDS - described_class.manifests.keys).to be_empty
    end

    it 'gives the harness-driven kinds the full set' do
      %i[main command timed].each do |kind|
        expect(described_class.manifests[kind]).to eq(described_class::FULL)
      end
    end

    it 'lists the read-only tools for a sub-agent' do
      expect(described_class.manifests[:sub_agent]).to include('file.read', 'ui.dialog')
    end

    # The launcher tools are declared here, not hardcoded: 'agent.*' makes config
    # the source of truth for WHICH kind is offered them (a job's depth then decides
    # whether it keeps them - see the sub_agent note in config/tool_manifests.yml).
    it 'declares the agent.* launchers for a sub-agent' do
      expect(described_class.manifests[:sub_agent]).to include('agent.*')
      expect(described_class.admits_namespace?(:sub_agent, 'agent')).to be(true)
    end

    it 'names no write or execute tool for a sub-agent' do
      expect(described_class.manifests[:sub_agent])
        .not_to include('run.command', 'file.write', 'file.patch', 'file.delete',
                        'dir.create', 'dir.delete', 'git.patch')
      expect(described_class.admits_tool?(:sub_agent, 'git.patch')).to be(false)
    end

    it 'names no tool that writes harness state shared with the main agent' do
      expect(described_class.manifests[:sub_agent])
        .not_to include('ui.note', 'memory.add', 'memory.delete', 'plan.add', 'plan.delete')
    end

    it 'names no web.fetch for a sub-agent (its consent axis is unsettled there)' do
      expect(described_class.manifests[:sub_agent]).not_to include('web.fetch')
    end

    # A peer that may write is its own TYPE row, not a widening of the read-only one.
    it 'names a writing sub-agent type with the full set' do
      expect(described_class.manifests[:sub_agent_writer]).to eq(described_class::FULL)
      expect(described_class.admits_tool?(:sub_agent_writer, 'file.write')).to be(true)
    end
  end

  describe '.names_for' do
    it 'is the whole registry for a kind marked full' do
      reg = registry_with('file.read', 'run.command')

      %i[main command timed].each do |kind|
        expect(described_class.names_for(kind, reg)).to eq(%w[file.read run.command])
      end
    end

    it 'is the YAML list for a kind the file lists' do
      with_manifest_file(temp_manifest('exact'))
      File.write(@path, "kind:\n  - git.diff\n  - file.read\n  - file.list\n")
      reg = registry_with('file.read', 'file.list', 'git.diff')

      # An exact-name list passes through: the admitted set IS the YAML list.
      admitted = described_class.names_for(:kind, reg)
      expect(admitted).to eq(%w[file.list file.read git.diff])
    end

    it 'raises on a kind the file does not name' do
      expect { described_class.names_for(:nope, registry_with('file.read')) }
        .to raise_error(HarnessError, /no tool manifest for job kind nope/)
    end

    it 'is the whole registry for the FULL marker and for no kind at all' do
      reg = registry_with('file.read', 'run.command')

      expect(described_class.names_for(described_class::FULL, reg)).to eq(%w[file.read run.command])
      expect(described_class.names_for(nil, reg)).to eq(%w[file.read run.command])
    end

    # A typo would otherwise silently produce a smaller agent.
    it 'raises when the manifest names a tool the run does not have' do
      reg = registry_with(described_class.manifests[:sub_agent] - ['file.info'])

      expect { described_class.names_for(:sub_agent, reg) }
        .to raise_error(HarnessError, /does not have: file.info/)
    end
  end

  # A pattern list: exact names, "ns.*" wildcards, a "*" catch-all, and "!x"
  # negations. A tool is given iff it matches >=1 positive and no negation.
  describe 'pattern lists (wildcards, catch-all, negation)' do
    it 'expands a namespace wildcard to the tools in that namespace' do
      with_manifest_file(temp_manifest('wild'))
      File.write(@path, "researcher:\n  - file.*\n")
      reg = registry_with('file.read', 'file.write', 'run.command')

      expect(described_class.names_for(:researcher, reg)).to eq(%w[file.read file.write])
    end

    it 'removes a name via a negation' do
      with_manifest_file(temp_manifest('neg'))
      File.write(@path, "kind:\n  - \"*\"\n  - \"!run.command\"\n")
      reg = registry_with('file.read', 'run.command', 'git.log')

      # The catch-all admits everything; the negation drops run.command.
      expect(described_class.names_for(:kind, reg)).to eq(%w[file.read git.log])
    end

    it 'combines a wildcard with a namespace-negation' do
      with_manifest_file(temp_manifest('wildneg'))
      File.write(@path, "kind:\n  - file.*\n  - \"!file.delete\"\n")
      reg = registry_with('file.read', 'file.delete', 'git.log')

      expect(described_class.names_for(:kind, reg)).to eq(%w[file.read])
    end

    it 'allows a wildcard that matches nothing (a kind may name a future namespace)' do
      with_manifest_file(temp_manifest('nowild'))
      File.write(@path, "kind:\n  - file.*\n  - future.*\n")
      reg = registry_with('file.read')

      expect { described_class.names_for(:kind, reg) }.not_to raise_error
      expect(described_class.names_for(:kind, reg)).to eq(%w[file.read])
    end

    it 'does NOT treat a negation as a required tool (a !name needs no match)' do
      with_manifest_file(temp_manifest('negmissing'))
      File.write(@path, "kind:\n  - \"*\"\n  - \"!absent.tool\"\n")
      reg = registry_with('file.read')

      expect { described_class.names_for(:kind, reg) }.not_to raise_error
    end

    # An exact POSITIVE name the run lacks is still a typo worth catching.
    it 'raises when an exact positive pattern names a tool the run lacks' do
      with_manifest_file(temp_manifest('miss'))
      File.write(@path, "kind:\n  - file.read\n  - file.nope\n")
      reg = registry_with('file.read')

      expect { described_class.names_for(:kind, reg) }
        .to raise_error(HarnessError, /does not have: file.nope/)
    end
  end

  # issue #652: MCP tools are "<server>.<tool>", so a kind gets - and the builder
  # connects - a server exactly when its patterns admit that server's namespace.
  describe '.admits_namespace?' do
    it 'admits every namespace for a full kind, FULL, or no kind' do
      expect(described_class.admits_namespace?(nil, 'fs')).to be(true)
      expect(described_class.admits_namespace?(described_class::FULL, 'fs')).to be(true)
      %i[main command timed].each do |kind|
        expect(described_class.admits_namespace?(kind, 'fs')).to be(true), kind.to_s
      end
    end

    it 'admits every namespace for the sub_agent list, which holds mcp:*' do
      expect(described_class.admits_namespace?(:sub_agent, 'fs')).to be(true)
      expect(described_class.admits_namespace?(:sub_agent, 'blender')).to be(true)
    end

    it 'admits a namespace named as a wildcard, a catch-all, or an exact tool' do
      with_manifest_file(temp_manifest('ns'))
      File.write(@path, <<~YAML)
        wildcard: [ "blender.*" ]
        catchall: [ "*" ]
        exact: [ "blender.render" ]
        denied: [ "blender.*", "!blender.*" ]
      YAML

      expect(described_class.admits_namespace?(:wildcard, 'blender')).to be(true)
      expect(described_class.admits_namespace?(:catchall, 'blender')).to be(true)
      expect(described_class.admits_namespace?(:exact, 'blender')).to be(true)
      # A negation that drops the whole namespace removes it.
      expect(described_class.admits_namespace?(:denied, 'blender')).to be(false)
    end
  end

  # The builder's grants and its reach wording are READ through this, not stored as a
  # flag beside the table.
  describe '.admits_tool?' do
    it 'reads the entry a type or kind names' do
      expect(described_class.admits_tool?(nil, 'file.write')).to be(true)
      expect(described_class.admits_tool?(described_class::FULL, 'run.command')).to be(true)
      expect(described_class.admits_tool?(:sub_agent, 'file.read')).to be(true)
      expect(described_class.admits_tool?(:sub_agent, 'file.write')).to be(false)
      expect(described_class.admits_tool?(:sub_agent, 'ui.notify')).to be(false)
      expect(described_class.admits_tool?(:sub_agent, 'jobs.await')).to be(true)
      expect(described_class.admits_tool?(:sub_agent_writer, 'file.write')).to be(true)
    end

    it 'follows a negation, exactly as names_for does' do
      with_manifest_file(temp_manifest('admits'))
      File.write(@path, <<~YAML)
        kind:
          - "*"
          - "!file.write"
      YAML

      expect(described_class.admits_tool?(:kind, 'file.read')).to be(true)
      expect(described_class.admits_tool?(:kind, 'file.write')).to be(false)
    end

    it 'is false for a name the file does not carry' do
      expect(described_class.admits_tool?(:nope, 'file.read')).to be(false)
    end
  end

  # #687: the reserved "mcp:*" token admits the tools of every MCP server the run
  # connects. Server names come from the config, so no pattern list can name them
  # one by one; names_for resolves the token against +mcp_names+ (and without
  # them the token admits nothing), admits_namespace? reads it as "any server".
  describe 'the "mcp:*" token' do
    it 'admits the MCP tool names handed in as mcp_names, and nothing without them' do
      with_manifest_file(temp_manifest('mcpos'))
      File.write(@path, "kind:\n  - \"mcp:*\"\n  - file.read\n")
      reg = registry_with('file.read', 'fs.read_file')

      expect(described_class.names_for(:kind, reg)).to eq(%w[file.read])
      expect(described_class.names_for(:kind, reg, mcp_names: ['fs.read_file']))
        .to eq(%w[file.read fs.read_file])
    end

    it 'exempts the token from the missing-positive check' do
      with_manifest_file(temp_manifest('mcpmiss'))
      File.write(@path, "kind:\n  - \"mcp:*\"\n  - file.read\n")
      reg = registry_with('file.read')

      expect { described_class.names_for(:kind, reg) }.not_to raise_error
    end

    it 'drops the MCP tools when the token is negated' do
      with_manifest_file(temp_manifest('mcpneg'))
      File.write(@path, "kind:\n  - \"*\"\n  - \"!mcp:*\"\n")
      reg = registry_with('file.read', 'fs.read_file')

      expect(described_class.names_for(:kind, reg, mcp_names: ['fs.read_file']))
        .to eq(%w[file.read])
      expect(described_class.admits_namespace?(:kind, 'fs')).to be(false)
    end
  end

  describe 'the manifest file' do
    it 'treats a missing file as no manifests at all' do
      with_manifest_file(File.join(Dir.tmpdir, "harness-no-manifests-#{Process.pid}.yml"))

      expect(described_class.manifests).to eq({})
      expect { described_class.names_for(:sub_agent, registry_with('file.read')) }
        .to raise_error(HarnessError, /no tool manifest for job kind sub_agent/)
    end

    it 'accepts a kind named by a string and an entry given as full' do
      with_manifest_file(temp_manifest('full'))
      File.write(@path, "sub_agent: full\n")

      expect(described_class.names_for('sub_agent', registry_with('file.read', 'run.command')))
        .to eq(%w[file.read run.command])
    end

    it 'raises on an entry that is neither full nor a list' do
      with_manifest_file(temp_manifest('notalist'))
      File.write(@path, "sub_agent: file.read\n")

      expect { described_class.manifests }
        .to raise_error(HarnessError, /sub_agent in .* is neither 'full' nor a list/)
    end

    it 'raises on a malformed YAML file' do
      with_manifest_file(temp_manifest('broken'))
      File.write(@path, "sub_agent: [file.read\n")

      expect { described_class.manifests }
        .to raise_error(HarnessError, /invalid tool manifest file/)
    end
  end
end
