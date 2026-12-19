# frozen_string_literal: true

require_relative "file_list"
require_relative "harness_error"
require_relative "harness"
require_relative "mcp/manager"
require_relative "tool_manifest"
require_relative "session_locator"
require_relative "system_saver"

# Build harness - and with it the run's ONE Mcp::Manager (#687).
class HarnessFactory
  def initialize(
    registry:,
    locator:,
    settings:,
    file_list:,
    system_saver:,
    logger:
  )
    @registry     = registry
    @locator      = locator
    @settings     = settings
    @file_list    = file_list
    @system_saver = system_saver
    @logger       = logger
    # The run's ONE MCP manager (#687): built here, shared by every job's
    # Harness, so each server connects once per run.
    @mcp_manager = Mcp::Manager.new(logger:)
  end

  attr_reader :registry,
    :locator,
    :settings,
    :file_list,
    :system_saver,
    :logger,
    :mcp_manager

  # The run owner closes the shared manager once, at the end of the run (#687).
  def close_mcp
    @mcp_manager.close
  end

  def add_harness_job(
    kind:,
    dependencies: [],
    requested_by: nil,
    launch: nil,
    type: nil,
    resume_data: nil,
    base_file_list: nil,
    id: nil
  )
    job = @registry.add_job(kind:, dependencies:, requested_by:, launch:, type:, id:)
    build_for(job, resume_data:, base_file_list:) && job
  end

  def build_for(job, resume_data: nil, base_file_list: nil)
    raise HarnessError, "no job to attach a harness to" if job.nil?
    raise HarnessError, "job #{job.id} already has a harness" if job.harness

    # Whether this job may start peers (still under the nesting cap) decides both
    # whether the agent.* launcher tools are offered and whether it gets the run's
    # JobRegistry to back them. A job at the cap gets neither. Config
    # 'sub_agents.enabled: false' denies this to EVERY job (#622) - one lever
    # hides the whole agent.* family and blocks starting peers. (#631, #520)
    may_spawn = @settings.sub_agents_enabled? && @registry.may_spawn?(job)

    harness = Harness.new(
      job_file_list(base_file_list, job),
      settings: @settings,
      mcp: @mcp_manager,
      locator: @locator,
      resume_data:,
      logger: @logger,
      manifest: job_manifest(job),
      may_spawn:,
      role_note: sub_agent_role_note(job, may_spawn))

    harness.model_config.active_profile_id ||= @settings.resolved_profile_id
    harness.model_config.active_profile_name ||= @settings.resolved_profile_name
    harness.model_config.model ||= @settings.active_profile&.model

    # A sub-agent may start on a different profile than the run: config
    # 'sub_agents.models' names one per launch kind (#630). Applied AFTER the
    # seed above, so it wins over the inherited run profile. Only a FRESH job is
    # routed: a resumed job already restored its own saved profile (via resume),
    # and re-routing it would undo that. The main job is never routed.
    apply_sub_agent_profile(harness, job) if resume_data.nil?

    # The job's own harness reads its own job id, so a mid-loop save writes
    # THIS job's session file and not the foreground's.
    harness.session_manager.job_id = job.id
    # And it knows whether its job is the run's shown job, which is what decides
    # the stream posture (Harness#stream?): the stream feeds the spinner, and only
    # the shown job has one. A job the user switches to (/jobs) streams from its
    # next turn; a background job never does, whatever --stream says.
    harness.foreground = -> { @registry.foreground?(job.id) }
    # A job that may start peers (may_spawn above) also gets the run's JobRegistry,
    # so its offered agent.* tools can actually reach it; a job at the cap gets
    # neither the tools nor the registry. (#631, #520)
    harness.registry = @registry if may_spawn

    attach(harness, job)

    harness
  end

  private

  # The manifest that narrows a job: the entry its TYPE names, or - with no type -
  # its kind's. config/tool_manifests.yml is the ONE table (issue #731), so a peer
  # that may write gets that from its entry and nothing here hardcodes a tool name.
  def job_manifest(job)
    manifest_for(job.type || job.kind)
  end

  def manifest_for(kind_or_type)
    raise HarnessError, "no tool manifest for job kind or type #{kind_or_type}" \
      unless ToolManifest.manifests.key?(kind_or_type.to_sym)

    kind_or_type
  end

  # What a job's manifest admits. The two facts that are not the tool list itself -
  # which grants the job is built with, and what its identity block says about its
  # reach - are READ from the table instead of tracked as a flag beside it.
  def job_admits?(job, name)
    ToolManifest.admits_tool?(job_manifest(job), name)
  end

  # The identity block a sub-agent carries in its system message (issue #677). A
  # peer had no statement of what it was, so it concluded it was the primary
  # agent, addressed the user it never reaches, and read an empty agent.list as
  # "I am top level" rather than "I have no peers of my own". The block corrects
  # all of that and names the tools it actually has, since the base prompt's
  # advice (use ui.notify) does not apply to a job that has no such tool. It is
  # built here because only this factory knows the job id, its requester, and the
  # nesting allowance; it rides the single system message, so it survives a
  # rules re-read and every round of a conversable peer's chain.
  def sub_agent_role_note(job, may_spawn)
    return nil unless job.kind.to_sym == :sub_agent

    asked_by =
      job.requester_id ? "job ##{job.requester_id}" : "the agent that started you"
    nesting  =
      if may_spawn
        "You may start your own read-only peers with agent.explore / agent.spawn, " \
          "up to the run's nesting limit."
      else
        "You sit at the nesting limit, so you cannot start sub-agents: the agent " \
          "launcher tools are not offered to you."
      end

    # Identity first, then the ONE line that differs between the variants: what this
    # peer may reach in the tree (issue #731). Both are stated because an honest
    # identity block is the whole point of this block - and the reach is READ from the
    # job's manifest, so the sentence can never disagree with the tools it has.
    identity =
      "You are a background sub-agent (job ##{job.id}) started by #{asked_by} to work " \
        "the instruction below. You are not the primary agent, and the user is not " \
        "reading this conversation directly."
    reach =
      if job_admits?(job, "file.write")
        "You may create and change files."
      else
        "You have a read-only tool set: you may not create, change or delete files."
      end
    notify =
      if job_admits?(job, "ui.notify")
        "ui.notify IS available to you and prints straight to the user's console - " \
          "reserve it for something they need to see now, not for round-by-round " \
          "progress."
      else
        "You do not have the ui.notify tool: where the instructions above say to use " \
          "it for progress, that does not apply to you. Put progress and findings in " \
          "your final answer instead."
      end

    [
      "## You Are a Sub-Agent",
      identity,
      reach,
      "Your final answer is handed back to #{asked_by} as a message - that text is " \
        "the only thing it receives. Write it as a self-contained report for that " \
        "agent, not as a reply to a user.",
      notify,
      "ui.dialog is available, but you run in the background and a dialog would " \
        "interrupt the user mid-run. Prefer stating a reasonable assumption in your " \
        "answer; only ask when you truly cannot proceed without an answer.",
      "agent.list showing no peers means you have not started sub-agents of your own " \
        "- it does NOT mean you are the top-level agent. You were started by one.",
      nesting
    ].join("\n\n")
  end

  # Route a sub-agent to the profile its type names in config 'sub_agents.models'
  # (#630). Only kind :sub_agent is routed; an agent.explore / agent.spawn job is
  # picked by its launch, anything else (a /jobs add sub_agent) by the 'default'
  # entry. A missing id - or no entry at all - leaves the run's inherited profile in
  # place: a bad id logs a warning rather than crashing the spawn, since the profile
  # is just the model a research peer starts on, not something that should end a run.
  # The apply goes through the job's own session_manager (the exact /model path), so
  # the profile carries its per-connection params (context window, reasoning, sampling).
  def apply_sub_agent_profile(harness, job)
    return unless job.kind.to_sym == :sub_agent

    models = @settings.sub_agent_models
    profile_id = models[job.launch] || models[:default]
    if profile_id
      profile = @settings.find_profile(profile_id)
      if profile
        harness.session_manager.apply_profile(profile)
      else
        @logger.warn "no model profile '#{profile_id}' for sub-agent " \
          "#{job.launch || :default} - using the run's default profile"
      end
    end
    apply_sub_agent_params(harness, job)
  end

  # The per-type parameter overrides of 'sub_agents.params' (issue #714): the
  # lightweight alternative to naming a whole second profile in 'models' - the
  # resolved profile stays and only the named parameters move. They land as the
  # job's OWN session-level ParamOverrides (the #219 machinery), so they
  # persist with the sub-agent's session, survive a profile switch, and never
  # touch the foreground's parameters.
  def apply_sub_agent_params(harness, job)
    params = @settings.sub_agent_params
    entry  = params[job.launch] || params[:default]
    return if entry.nil? || entry.empty?

    overrides = harness.session_manager.param_overrides
    entry.each { |key, value| overrides.set(key, value) }
    @logger.info "sub-agent ##{job.id} params from config: " \
      "#{entry.map { |key, value| "#{key}=#{value}" }.join(', ')}"
  end

  # The grants a job is built with: the list the caller hands in (the run's own, for
  # the main job), the INHERITED list of a job that may write, or a fresh empty one.
  # Which is which is read from the manifest, never from a flag (issue #731): a peer's
  # own list is empty, so a job whose manifest admits file.write would block its first
  # write on a grant dialog that can never be denied for a background job (#609) - it
  # inherits the FileList of the job that asked for it, so its reach is the reach of
  # the agent that divided the work. A requester unreachable at build time (a resume
  # links edges only after every job exists) falls back to the run's own list.
  def job_file_list(base_file_list, job)
    return base_file_list if base_file_list
    return inherited_grants(job) if job_admits?(job, "file.write")

    fresh_file_list
  end

  # A writing peer works inside the reach of the agent that divided the work.
  def inherited_grants(job)
    job.requested_by&.harness&.file_list || @file_list
  end

  def fresh_file_list
    FileList.new(
      [],
      workdir: @locator.workdir,
      protected_dirs: @settings.protected_dirs,
      logger:)
  end

  def attach(harness, job)
    manager        = harness.session_manager
    manager.job_id = job.id
    job.attach_harness(harness)
    # A job's worker is part of what makes it a job: the thread that reads its
    # inbox and writes its own session. Built HERE, not lazily on the foreground's
    # first use - which left a restored or background job with no reader for its
    # queue (a save ask to it was never consumed).
    @registry.worker_for(job)
  end
end
