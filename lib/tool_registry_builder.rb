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
require_relative "tools/sleep_tool"
require_relative "tools/jobs_await_tool"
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
require_relative "tools/shell_run_tool"
require_relative "tools/web_fetch_tool"
require_relative "tools/tools_list_tool"
require_relative "tools/tools_search_tool"
require_relative "tools/skills_list_tool"
require_relative "tools/skills_read_tool"
require_relative "tools/memory_list_tool"
require_relative "tools/memory_read_tool"
require_relative "tools/memory_add_tool"
require_relative "tools/memory_search_tool"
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
require_relative "tools/harness_restart_tool"

# Builds the run's ToolRegistry from collaborators handed in, not from TurnEngine
# state (#286): the file cache, the run settings, the logger and the session
# locator all arrive as arguments, so the registry (and the MCP::Manager it
# loads) can be owned by the run's creator instead of being assembled inside
# the turn engine.
#
# The one remaining TurnEngine dependency is shell.run: CommandRunner's
# AUTO-APPROVE safety fork needs a live turn (client + session chain +
# tools_payload), so an engine-shaped object is passed straight through to the
# tool. Its spill_reader is the standalone SpillReader (issue #582), not the
# turn_engine: a spill read needs the job's own ResultSpill, not the turn engine.
class ToolRegistryBuilder
  # The run's SHARED Mcp::Manager (#687): its owner closes it, reports the
  # startup notes, saves the connected summary, and compares a resumed
  # session's saved servers against it (#48, #405).
  attr_reader :mcp

  attr_reader :logger

  def initialize(
    file_list:,
    file_cache:,
    settings:,
    logger:,
    locator:,
    mcp:,
    result_spill: nil,
    turn_engine: nil,
    # The job kind whose manifest (config/tool_manifests.yml) narrows this registry.
    manifest: ToolManifest::FULL,
    # Whether this job may start peers under the nesting cap (TurnEngineFactory
    # computes JobRegistry#may_spawn?(job)); when false the agent.* launchers are
    # neither registered nor offered. (#631)
    may_spawn: false
  )
    @file_list = file_list
    @file_cache = file_cache
    @settings  = settings
    @logger    = logger
    @locator   = locator
    @mcp       = mcp
    @result_spill = result_spill
    @turn_engine = turn_engine
    @manifest  = manifest
    @may_spawn = may_spawn
  end

  def build
    registry = ToolRegistry.new
    registry.register(Tools::EchoTool.new(logger:))
    registry.register(Tools::NotifyTool.new(logger:))
    registry.register(Tools::DialogTool.new(logger:))
    registry.register(Tools::GetTimeTool.new(logger:))
    registry.register(Tools::SleepTool.new(logger:))
    registry.register(Tools::JobsAwaitTool.new(@turn_engine, logger:))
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
      Tools::ShellRunTool.new(
        @file_list,
        @settings,
        turn_engine: @turn_engine,
        logger:))
    registry.register(
      Tools::WebFetchTool.new(
        @file_list,
        @settings,
        logger:))
    registry.register(Tools::ToolsListTool.new(registry, logger:))
    registry.register(Tools::ToolsSearchTool.new(registry, logger:))

    # The FS-backed stores (memories, plans, skills) are not TurnEngine state: each
    # is a stateless reader over its on-disk dir, so the tools that serve them get
    # their own instance built here from the run's workdir. /memory, /plans and
    # /skills build the same store from the same workdir - the dir is the single
    # source of truth, so the tool side and the command side cannot drift (#286).
    # The note cap is the config 'max_memories:' key (#435); nil -> the default.
    skills    = Skills.new(@locator.workdir)
    memories  = Memories.new(@locator.workdir, max_memories: @settings.max_memories)
    plans     = Plans.new(@locator.workdir)

    registry.register(Tools::SkillsListTool.new(skills, logger:))
    registry.register(Tools::SkillsReadTool.new(skills, logger:))
    registry.register(Tools::MemoryListTool.new(memories, logger:))
    registry.register(Tools::MemoryReadTool.new(memories, logger:))
    registry.register(Tools::MemoryAddTool.new(memories, logger:))
    registry.register(Tools::MemoryDeleteTool.new(memories, logger:))
    registry.register(Tools::MemorySearchTool.new(memories, logger:))
    registry.register(Tools::PlanListTool.new(plans, logger:))
    registry.register(Tools::PlanReadTool.new(plans, logger:))
    registry.register(Tools::PlanAddTool.new(plans, logger:))
    registry.register(Tools::PlanDeleteTool.new(plans, logger:))
    registry.register(Tools::PlanSearchTool.new(plans, logger:))

    # issue #279: let the model FIND a saved session by what it was ABOUT, not
    # just count them. Read-only, over the run's own SessionLocator (the single
    # place that knows where sessions live) - no TurnEngine, no resume, no delete.
    registry.register(Tools::SessionsSearchTool.new(@locator, logger:))

    # harness.restart (issue #695): opt-in per run by config 'restart_tool'.
    # Restricted kinds never see it - their manifests (tool_manifests.yml) name
    # no 'harness.*' - and it only records a request: the run ends like /exit
    # and the bin/harness launcher re-enters the saved session on fresh code.
    #
    # Never under ACP (#794): the handshake sits behind run_acp's return, so a
    # request would be recorded and dropped.
    if @settings.restart_tool? && !@settings.acp?
      registry.register(Tools::HarnessRestartTool.new(@settings, logger:))
    end

    # The launcher tools exist for a job that may still nest (may_spawn: under
    # max_spawn_depth). WHICH kind is offered them is config/tool_manifests.yml
    # (its 'agent.*' pattern); here depth only decides whether the tools are
    # present for that pattern to match, so a job at the cap simply has none.
    # (#631, #520)
    if @may_spawn
      registry.register(Tools::AgentExploreTool.new(@turn_engine, logger:))
      # agent.spawn is the same launcher with a stays-open lifetime.
      registry.register(Tools::AgentSpawnTool.new(@turn_engine, logger:))
      # agent.list / agent.send are the parent-scoped half of the conversation:
      # find your own peers, message them.
      registry.register(Tools::AgentListTool.new(@turn_engine, logger:))
      registry.register(Tools::AgentSendTool.new(@turn_engine, logger:))
      # agent.close: the parent closes a peer it started.
      registry.register(Tools::AgentCloseTool.new(@turn_engine, logger:))
    end

    # MCP last, so a server tool whose name collides with a built-in is skipped
    # (the built-in wins) and the servers connect after the run's own tools exist.
    # And only the servers whose namespace this kind's manifest actually admits
    # (#652): a server's tools are "<server>.<tool>", so a kind that grants no MCP
    # namespace (patterns naming neither a server nor the "mcp:*" token) would have
    # every one filtered out by #only below - connecting it would be a wasted
    # subprocess spawn + handshake per job, and resume builds a TurnEngine per saved
    # job. Availability is declared in config/tool_manifests.yml, not decided here.
    @mcp.load(registry, admitted_mcp_servers)

    # The per-kind manifest is the whole allowlist (config/tool_manifests.yml).
    # It names 'agent.*' for the kinds that may nest; the launchers were registered
    # above only for a may_spawn job, so for a job at the cap the 'agent.*'
    # wildcard matches nothing and admits nothing. (#520, #631)
    # The "mcp:*" token (#687) resolves against the names the run's servers
    # contributed, which the manager records at connect/load time.
    allow = ToolManifest.names_for(
      @manifest,
      registry,
      mcp_names: @mcp.servers.flat_map(&:tool_names))
    admitted = registry.only(allow)
    # The meta-tools hold the registry they were REGISTERED into - the
    # pre-filter set - so for a kind whose manifest narrows it, tools.list
    # and tools.search would report tools the job may not call (#750's test:
    # time.sleep listed for a sub-agent, never callable). For `full` kinds
    # registered == admitted, which is why the leak stayed invisible until
    # sub_agent exposed it. Rebind both to the admitted set: the manifest is
    # the ONE source of enabled tools, and every surface - callable schema,
    # list, search - must be that same filtered set.
    if admitted.get("tools.list")
      admitted.register(Tools::ToolsListTool.new(admitted, logger:))
    end
    if admitted.get("tools.search")
      admitted.register(Tools::ToolsSearchTool.new(admitted, logger:))
    end
    admitted
  end

  private

  # The declared MCP servers this job's manifest actually admits a namespace for
  # (#652). A server's tools are "<server>.<tool>"; if no pattern in the kind's
  # manifest can admit that namespace, every tool the server would contribute is
  # dropped by #only anyway, so connecting it (a subprocess spawn + handshake) is
  # pure waste - and resume builds one TurnEngine per saved job. The manifest is the
  # single place that decides MCP availability.
  def admitted_mcp_servers
    Array(@settings.mcp_servers).select do |server|
      ToolManifest.admits_namespace?(@manifest, server[:name])
    end
  end
end
