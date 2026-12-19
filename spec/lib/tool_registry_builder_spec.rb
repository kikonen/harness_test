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
  def registry_for(restart_tool)
    Dir.mktmpdir do |dir|
      logger = Logger.new(File::NULL)
      yield ToolRegistryBuilder.new(
        file_list: FileList.new([], workdir: dir, logger:),
        file_cache: SessionFileCache.new,
        settings: SystemSettings.from_options({ restart_tool: }),
        mcp: Mcp::Manager.new(logger:),
        logger:,
        locator: SessionLocator.new(dir)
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
end
