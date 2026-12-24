# frozen_string_literal: true

require_relative "../command"
require_relative "../main_loop"

module Commands
  # /replay - print the tail of what the run RECORDED, the same entries a resume
  # redraws at startup (issue #458), without leaving the run. The record is the
  # registry's (issue #286), so the command reads it through the registry instead
  # of opening a saved file: what it shows is what the next resume would show.
  #
  # The SHAPE is the startup replay's, on purpose: the same UI::Renderer#line per
  # entry between two block rules. A record line is stored as its role (:user,
  # :response, a tool status, a :list payload), so redrawing it through the
  # renderer reproduces the line the user saw - a flattened table would not be the
  # replay any more. The limit picks HOW MANY of those lines to show; the record
  # itself is capped by the saved window (max_saved).
  class ReplayCommand < Command
    HELP = CommandHelp.new(
      usage: "replay [n] [job <id>|all]",
      summary: "Print the last recorded lines of the run - the same tail a " \
        "resume redraws - optionally how many, and for one job or every job",
      group: :session,
      forms: ["replay [n]", "replay [n] job <id>", "replay [n] all"],
      form_notes: {
        "replay [n]" => "the foreground job's tail, last n lines (default 10)",
        "replay [n] job <id>" => "one job's own tail - a trimmed job replays " \
          "the tail kept at trim; the count may also come after the id",
        "replay [n] all" => "every retained job's tail, each labelled"
      },
      see_also: %w[help session jobs sessions])

    # How many recorded lines one report shows when no count is given. The saved
    # window (max_saved) is the ceiling on what exists to show.
    DEFAULT_LIMIT = 10

    def handle(args)
      return emit_role(:note, "No registry - nothing recorded.") if registry.nil?

      parts = args.to_s.strip.split(/\s+/)
      return if limit_for(parts).nil?

      return show_every_job if parts.include?("all")

      show_job(job_for(parts))
    end

    private

    def limit_for(parts)
      index  = count_index(parts)
      @limit = index ? parts[index].to_i : DEFAULT_LIMIT
      return emit_role(:note, "limit 0 prints nothing") if @limit.zero?

      @limit
    end

    # The first bare number that is NOT the selector's own argument: the token
    # after `job` is the id, so every other bare number is the count and may sit
    # on either side of the selector ("20 all", "all 20", "job 1 20").
    def count_index(parts)
      selector = parts.index { |part| %w[all job].include?(part) }
      id_at    = selector && parts[selector] == "job" ? selector + 1 : nil
      parts.each_index.find { |i| i != id_at && parts[i].match?(/\A\d+\z/) }
    end

    def job_for(parts)
      return registry.foreground_job unless parts.index("job")

      parse_job(parts)
    end

    def parse_job(parts)
      raw = parts[parts.index("job") + 1].to_s
      return report_no_job("usage: replay job <id>") if raw.empty?

      id = raw.delete("#").to_i
      registry.job(id) || show_trimmed(id, raw)
    end

    # A trimmed job is off @jobs, but its history record carries the tail
    # snapshotted at trim - render that instead of claiming nothing is kept
    # (#755). An id the run never had, or one that rolled off the bounded list,
    # stays "not retained".
    def show_trimmed(id, raw)
      entry = registry.history_entry(id)
      return report_no_job("job #{raw} is not retained by this run") if entry.nil?

      tag = "[job #{entry.id} #{entry.kind}]"
      render_block(
        "Replay #{tag} (#{entry.kind}, #{entry.status} - tail kept at trim)",
        entry.replay_tail)
      nil
    end

    def report_no_job(message)
      emit_role(:error, message)
      nil
    end

    def show_job(job)
      return if job.nil?

      # The header names the job with the modeline/spinner tag (issue #548), plus
      # FOREGROUND for the one the next prompt reaches.
      tag = MainLoop.job_tag(job).to_s
      tag += " FOREGROUND" if registry.foreground?(job.id)
      header  = "Replay #{tag} (#{job.kind}, #{job.status})"
      entries = registry.replay_tail_for_job(job.id)
      render_block(header, entries)
    end

    def show_every_job
      registry.jobs.each { |job| show_job(job) }
    end

    # The startup replay's layout (StartupBanner#print_resume_replay): rule, one header
    # line, the entries through the renderer, rule. The renderer is built the way
    # Reporting builds one (the sink's palette wins, then the run's settings) so
    # a command with no harness of its own paints the same lines the run does.
    def render_block(header, entries)
      return emit_role(:note, "#{header}: nothing recorded") if entries.empty?

      shown = tail_of(entries)
      renderer = UI::Renderer.new(
        palette: UI::Renderer.palette_for(ui:, settings:),
        markdown: settings&.markdown?,
        markdown_max_width: settings&.markdown_max_width,
        reasoning_lines: settings&.reasoning_lines,
        ui:)
      rule = "-" * UI::Renderer::RULE_WIDTH

      ui.puts
      ui.puts rule
      ui.puts "#{header}: #{shown.size} of #{entries.size} recorded lines"
      shown.each do |entry|
        line = renderer.line(
          type: entry[:type],
          content: entry[:content],
          origin: entry[:origin])
        # An entry the reasoning posture renders to nothing prints nothing (#784).
        ui.puts line unless line.empty?
      end
      ui.puts rule
      ui.flush if ui.respond_to?(:flush)
    end

    def tail_of(entries)
      return entries if @limit >= entries.size

      entries.last(@limit)
    end
  end
end
