# frozen_string_literal: true

module UI
  # The console's stream when there is no terminal to write to. Under ACP stdout
  # is the protocol's wire (#827), so a terminal line cannot go there - and
  # stderr is the CLIENT's to collect or discard, which the harness cannot
  # promise. The session log is ours: the run's events are already in it and the
  # startup line names its path.
  #
  # It writes THROUGH the run's one Logger rather than opening the file: two
  # Logger objects on one path keep their own file positions and lose each
  # other's writes (SessionLogger's memo, analysis/548).
  class LogSink
    def initialize(logger)
      @logger = logger
    end

    # IO#puts puts EVERY argument on its own line, so the log gets the same
    # shape. A bare puts - a blank separator on a terminal - logs nothing.
    def puts(*args)
      args.each { |line| @logger.info line.to_s }
    end

    def print(text)
      @logger.info text
    end

    # The logger writes through; there is nothing of ours to flush.
    def flush; end
  end
end
