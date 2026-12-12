# frozen_string_literal: true

require_relative "tool_registry"
require_relative "tool_manifest"
require_relative "spill_reader"
require_relative "mcp/manager"
require_relative "skills"
require_relative "memories"
require_relative "plans"
require_relative "error_text"

require_relative "tools/echo_tool"
require_relative "tools/notify_tool"
require_relative "tools/dialog_tool"
require_relative "tools/get_time_tool"
require_relative "tools/file_list_tool"
require_relative "tools/file_read_tool"
require_relative "tools/file_image_tool"
require_relative "tools/file_write_tool"
require_relative "tools/file_rename_tool"
require_relative "tools/file_delete_tool"
require_relative "tools/file_search_tool"
require_relative "tools/file_patch_tool"
require_relative "tools/file_copy_tool"
require_relative "tools/file_info_tool"
require_relative "tools/file_touch_tool"
require_relative "tools/note_tool"
require_relative "tools/dir_create_tool"
require_relative "tools/dir_delete_tool"
require_relative "tools/git_diff_tool"
require_relative "tools/git_show_tool"
require_relative "tools/git_status_tool"
require_relative "tools/git_log_tool"
require_relative "tools/git_grep_tool"
require_relative "tools/git_patch_tool"
require_relative "tools/run_command_tool"
require_relative "tools/web_fetch_tool"
require_relative "tools/tools_list_tool"
require_relative "tools/tools_search_tool"
require_relative "tools/skills_list_tool"
require_relative "tools/skills_read_tool"
require_relative "tools/memory_list_tool"
require_relative "tools/memory_read_tool"
require_relative "tools/memory_add_tool"
require_relative "tools/plan_list_tool"
require_relative "tools/plan_read_tool"
require_relative "tools/plan_add_tool"
require_relative "tools/plan_delete_tool"
require_relative "tools/plan_search_tool"
require_relative "tools/memory_delete_tool"
require_relative "tools/sessions_search_tool"
require_relative "tools/agent_explore_tool"
require_relative "tools/agent_spawn_tool"
require_relative "tools/agent_list_tool"
require_relative "tools/agent_send_tool"
require_relative "tools/agent_close_tool"

# Builds the run's ToolRegistry from collaborators handed in, not from Harness
# state (#286): the file cache, the run settings, the logger and the session
# locator all arrive as arguments, so the registry (and the MCP::Manager it
# loads) can be owned by the run's creator instead of being assembled inside
# the turn engine.
#
# The one remaining Harness dependency is run.command: CommandRunner's
# AUTO-APPROVE safety fork needs a live turn (client + session chain +
# tools_payload), so a harness-shaped object is passed straight through to the
# tool. Its spill_reader is the standalone SpillReader (issue #582), not the
# harness: a spill read needs the job's own ResultSpill, not the turn engine.
class ToolRegistryBuilder
  # The Mcp::Manager this build connected, so its owner can close it, report
  # its startup notes, save its connected_summary, and compare a resumed
  # session's saved servers against it (#48, #405). Built here, not in Harness.
  attr_reader :mcp

  attr_reader :logger

  def initialize(
    file_list:,
    file_cache:,
    settings:,
    logger:,
    locator:,
    result_spill: nil,
    harness: nil,
    # The job kind whose manifest (config/tool_manifests.yml) narrows this registry.
    manifest: ToolManifest::FULL
  )
    @file_list = file_list
    @file_cache = file_cache
    @settings  = settings
    @logger    = logger
    @locator   = locator
    @result_spill = result_spill
    @harness   = harness
    @manifest  = manifest
    @mcp       = Mcp::Manager.new(logger:)
  end

  def build
    registry = ToolRegistry.new
    registry.register(Tools::EchoTool.new(logger:))
    registry.register(Tools::NotifyTool.new(logger:))
    registry.register(Tools::DialogTool.new(logger:))
    registry.register(Tools::GetTimeTool.new(logger:))
    registry.register(Tools::FileListTool.new(@file_list, logger:))

    registry.register(
      Tools::FileReadTool.new(
        @file_list,
        @file_cache,
        spill_reader: @result_spill && SpillReader.new(
          file_list: @file_list,
          result_spill: @result_spill,
          output_result_bytes: @settings.output_result_bytes ||
            OutputBudget::DEFAULT_RESULT_BYTES),
        logger:))

    registry.register(Tools::FileImageTool.new(@file_list, logger:))
    registry.register(Tools::FileWriteTool.new(@file_list, @file_cache, logger:))
    registry.register(Tools::FileRenameTool.new(@file_list, @file_cache, logger:))
    registry.register(Tools::FileDeleteTool.new(@file_list, @file_cache, logger:))
    registry.register(Tools::FileSearchTool.new(@file_list, logger:))
    registry.register(Tools::FilePatchTool.new(@file_list, @file_cache, logger:))
    registry.register(Tools::FileCopyTool.new(@file_list, logger:))
    registry.register(Tools::FileTouchTool.new(@file_list, @file_cache, logger:))
    registry.register(Tools::FileInfoTool.new(@file_list, logger:))
    registry.register(Tools::DirCreateTool.new(@file_list, logger:))
    registry.register(
      Tools::DirDeleteTool.new(
        @file_list,
        file_cache: @file_cache,
        logger:))
    registry.register(Tools::NoteTool.new(logger:))
    registry.register(Tools::GitDiffTool.new(@file_list, logger:))
    registry.register(Tools::GitShowTool.new(@file_list, logger:))
    registry.register(Tools::GitStatusTool.new(@file_list, logger:))
    registry.register(Tools::GitLogTool.new(@file_list, logger:))
    registry.register(Tools::GitGrepTool.new(@file_list, logger:))
    registry.register(Tools::GitPatchTool.new(@file_list, @file_cache, logger:))
    registry.register(
      Tools::RunCommandTool.new(
        @file_list,
        @settings,
        harness: @harness,
        logger:))
    registry.register(
      Tools::WebFetchTool.new(
        @file_list,
        @settings,
        logger:))
    registry.register(Tools::ToolsListTool.new(registry, logger:))
    registry.register(Tools::ToolsSearchTool.new(registry, logger:))

    # The FS-backed stores (memories, plans, skills) are not Harness state: each
    # is a stateless reader over its on-disk dir, so the tools that serve them get
    # their own instance built here from the run's workdir. /memory, /plans and
    # /skills build the same store from the same workdir - the dir is the single
    # source of truth, so the tool side and the command side cannot drift (#286).
    # The note cap is the config 'max_memories:' key (#435); nil -> the default.
    skills    = Skills.new(@file_list.workdir)
    memories  = Memories.new(@file_list.workdir, max_memories: @settings.max_memories)
    plans     = Plans.new(@file_list.workdir)

    registry.register(Tools::SkillsListTool.new(skills, logger:))
    registry.register(Tools::SkillsReadTool.new(skills, logger:))
    registry.register(Tools::MemoryListTool.new(memories, logger:))
    registry.register(Tools::MemoryReadTool.new(memories, logger:))
    registry.register(Tools::MemoryAddTool.new(memories, logger:))
    registry.register(Tools::MemoryDeleteTool.new(memories, logger:))
    registry.register(Tools::PlanListTool.new(plans, logger:))
    registry.register(Tools::PlanReadTool.new(plans, logger:))
    registry.register(Tools::PlanAddTool.new(plans, logger:))
    registry.register(Tools::PlanDeleteTool.new(plans, logger:))
    registry.register(Tools::PlanSearchTool.new(plans, logger:))

    # issue #279: let the model FIND a saved session by what it was ABOUT, not
    # just count them. Read-only, over the run's own SessionLocator (the single
    # place that knows where sessions live) - no Harness, no resume, no delete.
    registry.register(Tools::SessionsSearchTool.new(@locator, logger:))

    # agent.explore is registered only for an agent the run gave a JobRegistry
    # to (HarnessFactory wires it for the main job): a sub-agent's harness has
    # no registry, so a peer cannot nest a peer of its own.
    if @harness.respond_to?(:registry)
      registry.register(Tools::AgentExploreTool.new(@harness, logger:))
      # agent.spawn is the same launcher with a stays-open lifetime; the
      # sub_agent manifest whitelist keeps it off peers, so no nesting.
      registry.register(Tools::AgentSpawnTool.new(@harness, logger:))
      # agent.list / agent.send are the parent-scoped half of the conversation:
      # find your own peers, message them. Registry-gated like the launchers.
      registry.register(Tools::AgentListTool.new(@harness, logger:))
      registry.register(Tools::AgentSendTool.new(@harness, logger:))
      # agent.close ends the explicit-close lifetime: the parent closes a peer it
      # started. Registry-gated and parent-only like list/send.
      registry.register(Tools::AgentCloseTool.new(@harness, logger:))
    end

    # MCP last, so a server tool whose name collides with a built-in is skipped
    # (the built-in wins) and the servers connect after the run's own tools exist.
    @mcp.load(registry, @settings.mcp_servers)

    registry.only(ToolManifest.names_for(@manifest, registry))
  end
end
