# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'tool_registry_builder'
require 'file_list'
require 'session_file_cache'
require 'session_locator'
require 'system_settings'

# The builder gate for harness.restart (issue #695): the tool exists only for
# a run whose config opted in. WHICH kind sees it is the manifest's business
# (tool_manifests.yml); this pins only registration.
RSpec.describe ToolRegistryBuilder do
  def registry_for(restart_tool, manifest: ToolManifest::FULL, acp: false)
    Dir.mktmpdir do |dir|
      logger = Logger.new(File::NULL)
      yield ToolRegistryBuilder.new(
        file_list: FileList.new([], workdir: dir, logger:),
        file_cache: SessionFileCache.new,
        settings: SystemSettings.from_options({ restart_tool:, acp: }),
        mcp: Mcp::Manager.new(logger:),
        logger:,
        locator: SessionLocator.new(dir),
        manifest:
      ).build
    end
  end

  it 'registers harness.restart when the config gate is on' do
    registry_for(true) do |registry|
      expect(registry.names).to include('harness.restart')
    end
  end

  it 'does not register it by default' do
    registry_for(false) do |registry|
      expect(registry.names).not_to include('harness.restart')
    end
  end

  # issue #794: under ACP the relaunch handshake is unreachable, so the tool is
  # not offered at all rather than offered and then refused.
  it 'does not register it under ACP even when the config gate is on' do
    registry_for(true, acp: true) do |registry|
      expect(registry.names).not_to include('harness.restart')
    end
  end

  # The manifest is the ONE source of enabled tools (issue #750): a kind whose
  # manifest narrows the set must not be TOLD about tools it may not call
  # either - tools.list / tools.search report the admitted set, not the
  # pre-filter registry they were registered into.
  describe 'a manifest-narrowed kind' do
    it 'lists exactly the admitted tools from tools.list' do
      registry_for(false, manifest: :sub_agent) do |registry|
        out = registry.get('tools.list').execute({})
        expect(out).to include('file.read -')
        expect(out).not_to include('file.write -')
        expect(out).not_to include('run.command -')
        expect(out.split("\n").size).to eq(registry.names.size)
      end
    end

    it 'searches only the admitted tools' do
      registry_for(false, manifest: :sub_agent) do |registry|
        out = registry.get('tools.search').execute('query' => 'file.write')
        expect(out).to eq("no tools match 'file.write'")
      end
    end

    it 'admits the inert time.* pair' do
      registry_for(false, manifest: :sub_agent) do |registry|
        expect(registry.names).to include('time.sleep', 'time.now')
      end
    end

    it 'admits the in-turn wait (jobs.await, #773)' do
      registry_for(false, manifest: :sub_agent) do |registry|
        expect(registry.names).to include('jobs.await')
      end
    end
  end
end