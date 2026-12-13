# frozen_string_literal: true

# The ONE classifier for what a submitted line means, shared by the idle
# dispatcher (CommandHandler#handle) and the live note read
# (MainLoop#read_pending_note?). The two paths run the same kind of line
# differently (an idle bare line is a turn, a live bare line is a note), but
# they MUST agree on which kind a line is - a "!cmd" that classifies as a bang
# on one path and as free text on the other is the issue #647 bug.
module InputKind
  BANG  = "!"
  SLASH = "/"

  def self.of(text)
    t = text.to_s.strip
    return :bang  if t.start_with?(BANG)
    return :slash if t.start_with?(SLASH)

    :text
  end
end
