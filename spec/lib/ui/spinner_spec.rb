# frozen_string_literal: true

require 'ui'
require 'stringio'

# The Spinner suite (issue #74 / #40): the class lives in the `UI` namespace.
# Single-thread I/O model (issue #40): start/stop are pure state changes
# (no background thread). update_detail re-points message/suffix without
# restarting the animation. The output console is injected ONCE at
# construction (ui:); render!/clear_line write to that console with no
# per-call stream argument and no global fallback. The main thread calls
# render! on each drain tick. Tests assert the frame text by constructing
# the spinner against a captured StringIO-backed UI::Console, not via
# sleep-based thread observation - no $stdout/$stdin globals anywhere.

# A sink that REPORTS a terminal size the way a real terminal File does
# (#winsize -> [rows, columns]); StringIO alone has no #winsize, so the
# detection path would never be exercised without it.
class SizedSink < StringIO
  def initialize(rows, columns)
    super(+'')
    @winsize = [rows, columns]
  end

  attr_reader :winsize

  def tty?
    false
  end
end

# A sink whose reported size CHANGES between frames - a live terminal resize.
class ResizingSink < SizedSink
  attr_accessor :winsize
end

RSpec.describe UI::Spinner do
  # A non-capturing console for examples that only need a valid constructor
  # argument (state queries).
  def quiet_console
    UI::Console.new(stdout: StringIO.new)
  end

  # Build the spinner bound to a fresh captured console; run the block with
  # it (typically start / render! / stop), then return the captured output
  # string.
  def capture(*args, &block)
    io      = StringIO.new
    spinner = described_class.new(*args, ui: UI::Console.new(stdout: io))
    yield(spinner)
    io.string
  end

  def capture_for_sink(rows:, columns:)
    io      = SizedSink.new(rows, columns)
    spinner = described_class.new('Working', 'x' * 200,
                                  ui: UI::Console.new(stdout: io))
    spinner.start
    spinner.render!
    spinner.stop
    io.string
  end

  describe 'construction' do
    it 'defaults to the "Working" message with no suffix' do
      spinner = described_class.new(ui: quiet_console)
      expect(spinner.instance_variable_get(:@message)).to eq('Working')
      expect(spinner.instance_variable_get(:@suffix)).to be_nil
    end

    it 'accepts a custom message and a plain-string suffix (issue #115)' do
      suffix = '🧠 ctx 42133/65536 (64%)'
      spinner = described_class.new('Sending to gpt-x', suffix, ui: quiet_console)
      expect(spinner.instance_variable_get(:@message)).to eq('Sending to gpt-x')
      expect(spinner.instance_variable_get(:@suffix)).to eq(suffix)
    end

    it 'accepts a callable suffix that is stored for per-frame evaluation (issue #126)' do
      live = -> { 'ctx 9/10 (90%)' }
      spinner = described_class.new('Sending to gpt-x', live, ui: quiet_console)
      expect(spinner.instance_variable_get(:@suffix)).to be(live)
    end

    it 'requires a ui: console (no global stream fallback)' do
      expect { described_class.new }.to raise_error(ArgumentError, /ui/)
      expect { described_class.new(ui: nil) }
        .to raise_error(ArgumentError, /requires a ui: console/)
    end
  end

  describe '#render! and frame advancement' do
    it 'renders the frame, message and a string suffix on one line' do
      out = capture('Sending to gpt-x', '🧠 ctx 42133/65536 (64%)') do |spinner|
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Sending to gpt-x... 🧠 ctx 42133/65536 (64%)')
    end

    it 'renders only the message when no suffix is given' do
      out = capture('Working') do |spinner|
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Working...')
      # No stray trailing space before the line ends (suffix must be absent).
      expect(out).not_to include('Working... ')
    end
  # Issue #753: a dialog waiting on a person used to surface only as plain text
  # in the trailing badge, which is easy to miss and first to be dropped. The
  # marker is now a segment of its own - drawn after the glyph, with a glyph of
  # its own turning on its own cadence - so it is loud and a narrow terminal
  # sacrifices the working message before it.
  describe '#alert (issue #753: the action-needed marker)' do
    it 'is nil by default (renders nothing, frame format unchanged)' do
      spinner = described_class.new('Working', ui: quiet_console)
      expect(spinner.alert).to be_nil
      expect(spinner.line(0)).to eq("#{UI::Spinner::FRAMES[0]} Working...")
    end

    it 'draws its glyph and text right after the frame glyph' do
      out = capture('Working') do |spinner|
        spinner.alert = '! 1 dialog needs input'
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include(
        "#{UI::Spinner::FRAMES[0]} #{UI::Spinner::ALERT_FRAMES[0]} " \
        '! 1 dialog needs input Working...')
    end

    it 're-evaluates a callable alert every frame so it tracks live state' do
      waiting = 1
      out = capture('Working') do |spinner|
        spinner.alert = -> { waiting.zero? ? nil : "! #{waiting} waiting" }
        spinner.start
        spinner.render!
        waiting = 2
        spinner.render!
        spinner.stop
      end
      expect(out).to include('! 1 waiting')
      expect(out).to include('! 2 waiting')
    end

    it 'renders a nil alert value as nothing on the very next frame' do
      out = capture('Working') do |spinner|
        spinner.alert = '! need input'
        spinner.start
        spinner.render!
        spinner.alert = nil
        spinner.render!
        spinner.stop
      end
      expect(out).to include(
        "#{UI::Spinner::FRAMES[0]} #{UI::Spinner::ALERT_FRAMES[0]} ! need input")
      expect(out).to include("#{UI::Spinner::FRAMES[1]} Working...")
      expect(out).not_to include("#{UI::Spinner::FRAMES[1]} #{UI::Spinner::ALERT_FRAMES[0]}")
    end

    it 'falls back to no marker when the callable raises' do
      out = capture('Working') do |spinner|
        spinner.alert = -> { raise 'boom' }
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include("#{UI::Spinner::FRAMES[0]} Working...")
    end

    # The nested pulse: the marker turns on its OWN cadence (ALERT_STRIDE working
    # frames per marker glyph), so the line reads as two spinners and the one a
    # person must answer moves beside the working one instead of with it.
    it 'turns its own glyph on a slower cadence than the working glyph' do
      spinner = described_class.new('Working', ui: quiet_console)
      spinner.alert = '! need input'

      expect(spinner.line(0)).to include("#{UI::Spinner::ALERT_FRAMES[0]} ! need input")
      expect(spinner.line(1)).to include("#{UI::Spinner::ALERT_FRAMES[0]} ! need input")
      expect(spinner.line(2)).to include("#{UI::Spinner::ALERT_FRAMES[1]} ! need input")
    end
  end


    # The suffix is drawn VERBATIM: a leading blank reserves the rate number's
    # tens column and a trailing blank pads the tail segment to its fixed width
    # (issue #364). Only a blank-only suffix resolves to no suffix at all.
    it 'renders the suffix verbatim, both leading and trailing blanks' do
      out = capture('Working', '  ctx 1/2 (50%)  ') do |spinner|
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Working...   ctx 1/2 (50%)  ')
    end

    it 'resolves a blank-only suffix to no suffix' do
      out = capture('Working', '   ') do |spinner|
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to eq("\r\e[2K#{UI::Spinner::FRAMES[0]} Working...")
    end

    it 're-evaluates a callable suffix every frame so it tracks live state (issue #126)' do
      value = 'ctx 1/10 (10%)'
      out = capture('Sending to gpt-x', -> { value }) do |spinner|
        spinner.start
        spinner.render!
        # The "current" value changes; the next frame must show the new value.
        value = 'ctx 9/10 (90%)'
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Sending to gpt-x... ctx 1/10 (10%)')
      expect(out).to include('Sending to gpt-x... ctx 9/10 (90%)')
    end

    it 'falls back to no suffix when the callable raises' do
      out = capture('Working', -> { raise 'boom' }) do |spinner|
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Working...')
      expect(out).not_to include('Working... ')
    end

    it 'advances through frames sequentially' do
      out = capture('Working') do |spinner|
        spinner.start
        3.times { spinner.render! }
        spinner.stop
      end
      # Each frame uses the next glyph from FRAMES
      expect(out).to include(UI::Spinner::FRAMES[0])
      expect(out).to include(UI::Spinner::FRAMES[1])
      expect(out).to include(UI::Spinner::FRAMES[2])
    end

    it 'is a no-op when stopped' do
      out = capture('Working') do |spinner|
        spinner.render! # never started
      end
      expect(out).to eq('')
    end
  end

  describe '#running?' do
    it 'is true only between start and stop' do
      spinner = described_class.new(ui: quiet_console)
      expect(spinner.running?).to be(false)
      spinner.start
      expect(spinner.running?).to be(true)
      spinner.stop
      expect(spinner.running?).to be(false)
    end

    it 'does not raise when stop is called without start' do
      spinner = described_class.new(ui: quiet_console)
      expect { spinner.stop }.not_to raise_error
    end
  end

  describe '#update_detail (re-point without restarting, issue #40 follow-up)' do
    it 'updates only the message, keeps the existing suffix' do
      out = capture('Working', 'ctx 1/2 (50%)') do |spinner|
        spinner.start
        spinner.render!
        spinner.update_detail(message: 'Sending to gpt-x')
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Working... ctx 1/2 (50%)')
      expect(out).to include('Sending to gpt-x... ctx 1/2 (50%)')
    end

    it 'updates only the suffix, keeps the existing message' do
      out = capture('Working', 'ctx 1/2 (50%)') do |spinner|
        spinner.start
        spinner.render!
        spinner.update_detail(suffix: 'file.read')
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Working... ctx 1/2 (50%)')
      expect(out).to include('Working... file.read')
    end

    it 'accepts a callable suffix and keeps animating' do
      value = 'ctx 1/10 (10%)'
      out = capture('Working') do |spinner|
        spinner.start
        spinner.update_detail(suffix: -> { value })
        spinner.render!
        value = 'ctx 9/10 (90%)'
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Working... ctx 1/10 (10%)')
      expect(out).to include('Working... ctx 9/10 (90%)')
    end

    it 'is a no-op when nothing is passed' do
      spinner = described_class.new('Working', 'ctx 1/2 (50%)', ui: quiet_console)
      spinner.update_detail

      expect(spinner.instance_variable_get(:@message)).to eq('Working')
      expect(spinner.instance_variable_get(:@suffix)).to eq('ctx 1/2 (50%)')
    end
  end

  describe '#clear_line (issue #125)' do
    it 'clears the line with an ANSI erase escape, independent of glyph width' do
      # A double-width emoji in the suffix used to make the blank-space clear
      # one column short, leaving a stray ")" on the next line. The ANSI
      # erase-to-end escape clears the whole line regardless of width.
      suffix = '🧠 ctx 42133/65536 (64%)'
      out = capture('Sending to gpt-x', suffix) do |spinner|
        spinner.start
        spinner.render!
        spinner.clear_line
        spinner.stop
      end
      expect(out).to include("\e[2K")
    end

    # A spinner re-pointed by a :spinner_detail has not drawn a frame yet, so it
    # occupies no row. The erase that hands the row to printed output must then
    # write nothing - erasing a row nothing was drawn on clears someone else's
    # text (issue #614).
    it 'writes nothing when no frame was ever drawn' do
      out = capture('Working') do |spinner|
        spinner.start
        spinner.clear_line
        spinner.clear_line
        spinner.stop
      end
      expect(out).to eq('')
    end
  end

  describe '#line (deterministic frame text)' do
    it 'returns the correct frame string for a given index' do
      spinner = described_class.new('Working', 'ctx 1/2 (50%)', ui: quiet_console)
      expect(spinner.line(0)).to eq("#{UI::Spinner::FRAMES[0]} Working... ctx 1/2 (50%)")
    end

    it 'wraps around the FRAMES array' do
      spinner = described_class.new('Working', ui: quiet_console)
      expect(spinner.line(UI::Spinner::FRAMES.size)).to eq("#{UI::Spinner::FRAMES[0]} Working...")
    end
  end

  describe '#badge (issue #224 follow-up: live consent-mode badge at the END)' do
    it 'is nil by default (renders nothing, frame format unchanged)' do
      spinner = described_class.new('Working', ui: quiet_console)
      expect(spinner.badge).to be_nil
      expect(spinner.line(0)).to eq("#{UI::Spinner::FRAMES[0]} Working...")
    end

    it 'renders a plain-string badge at the end of the line' do
      out = capture('Working') do |spinner|
        spinner.badge = '[MANUAL]'
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include("#{UI::Spinner::FRAMES[0]} Working... [MANUAL]")
    end

    it 're-evaluates a callable badge every frame so it tracks live state' do
      mode = 'MANUAL'
      out = capture('Working') do |spinner|
        spinner.badge = -> { "[#{mode}]" }
        spinner.start
        spinner.render!
        mode = 'AUTO-APPROVE'
        spinner.render!
        spinner.stop
      end
      expect(out).to include("#{UI::Spinner::FRAMES[0]} Working... [MANUAL]")
      expect(out).to include("#{UI::Spinner::FRAMES[1]} Working... [AUTO-APPROVE]")
    end

    it 'renders a nil badge value as nothing on the very next frame' do
      out = capture('Working') do |spinner|
        spinner.badge = -> { '[MANUAL]' }
        spinner.start
        spinner.render!
        spinner.badge = -> { nil } # safety check switched off -> no badge
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Working... [MANUAL]')
      expect(out).to include("#{UI::Spinner::FRAMES[1]} Working...")
      # The SECOND frame must carry no badge at all (frame 0 legitimately
      # does, so the assertion is anchored on the second frame's glyph).
      expect(out).not_to include("#{UI::Spinner::FRAMES[1]} Working... [")
    end

    it 'combines a badge with a suffix' do
      out = capture('Working', 'ctx 1/2 (50%)') do |spinner|
        spinner.badge = '[AUTO-APPROVE]'
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include('Working... ctx 1/2 (50%) [AUTO-APPROVE]')
    end

    it 'falls back to no badge when the callable raises' do
      out = capture('Working') do |spinner|
        spinner.badge = -> { raise 'boom' }
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include("#{UI::Spinner::FRAMES[0]} Working...")
    end
  end

  # Issue #277: the turn's elapsed time, drawn right after the frame glyph so
  # the counter sits at a fixed column no matter what the message says.
  describe '#elapsed (issue #277: turn clock right after the glyph)' do
    it 'is nil by default (renders nothing, frame format unchanged)' do
      spinner = described_class.new('Working', ui: quiet_console)
      expect(spinner.elapsed).to be_nil
      expect(spinner.line(0)).to eq("#{UI::Spinner::FRAMES[0]} Working...")
    end

    it 'renders a plain-string elapsed segment between the glyph and the message' do
      out = capture('Sending to gpt-x') do |spinner|
        spinner.elapsed = '12s'
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include("#{UI::Spinner::FRAMES[0]} 12s Sending to gpt-x...")
    end

    it 're-evaluates a callable elapsed clock every frame' do
      secs = 0
      out = capture('Working', 'ctx 1/2 (50%)') do |spinner|
        spinner.elapsed = -> { "#{secs}s" }
        spinner.start
        spinner.render!
        secs = 3
        spinner.render!
        spinner.stop
      end
      expect(out).to include("#{UI::Spinner::FRAMES[0]} 0s Working... ctx 1/2 (50%)")
      expect(out).to include("#{UI::Spinner::FRAMES[1]} 3s Working... ctx 1/2 (50%)")
    end

    it 'renders nothing when the clock resolves to nil (task not started)' do
      out = capture('Working') do |spinner|
        spinner.elapsed = -> { nil }
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include("#{UI::Spinner::FRAMES[0]} Working...")
      expect(out).not_to include("#{UI::Spinner::FRAMES[0]}  Working")
    end

    it 'falls back to no segment when the clock raises' do
      out = capture('Working') do |spinner|
        spinner.elapsed = -> { raise 'boom' }
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include("#{UI::Spinner::FRAMES[0]} Working...")
    end
  end

  # Issue #364: the tok/s slot is redrawn every frame. Two defects, two fixes:
  # a frame was written with "\r" alone (cursor to column 0, NO erase) so any
  # frame SHORTER than the previous one left its tail on the line, and the
  # suffix resolution stripped the LEADING blank a padded rate number carries,
  # putting the number back in the position that shifts between frames.
  describe 'frame stability (issue #364)' do
    it 'erases the line before drawing every frame' do
      out = capture('Working') do |spinner|
        spinner.start
        2.times { spinner.render! }
        spinner.stop
      end
      expect(out.scan("\r\e[2K").size).to eq(2)
      expect(out).not_to match(/\r(?!\e\[2K)/)
    end

    it 'erases before a SHORTER frame, so its predecessor leaves no tail' do
      # The reported residue: the [STREAM] badge disappeared while a longer
      # frame was still on the line, and the leftover "]" read as "[MANUAL]REAM]".
      badge = '[STREAM] [MANUAL]'
      out = capture('Sending to model') do |spinner|
        spinner.badge = -> { badge }
        spinner.start
        spinner.render!
        badge = nil
        spinner.render!
        spinner.stop
      end
      last_frame = out.split("\e[2K").last
      expect(last_frame).to eq("#{UI::Spinner::FRAMES[1]} Sending to model...")
      expect(last_frame).not_to include('[')
    end

    it 'keeps a padded rate suffix in the same column across frames' do
      rates = [9.0, 99.9, 9.0]
      tick  = -1
      rate    = -> do
        LLM::UsageStats.rate_segment(rates[tick += 1], measured_by_server: false, pad: true)
      end
      spinner = described_class.new('Sending to model', rate, ui: quiet_console)
      spinner.badge = '[STREAM]'
      lines  = 3.times.map { |i| spinner.line(i) }
      # Nothing after the number moves: every frame is the same length even
      # though the rate itself changes width (9.0 vs 99.9).
      expect(lines.map(&:length).uniq).to eq([lines[0].length])
      expect(lines[0]).to include('~ 9.0 tok/s [STREAM]')
      expect(lines[1]).to include('~99.9 tok/s [STREAM]')
    end

    it 'renders a padded segment without shifting the badge after it' do
      out = capture('Working', -> { ' 9.0 tok/s' }) do |spinner|
        spinner.badge = '[STREAM]'
        spinner.start
        spinner.render!
        spinner.stop
      end
      expect(out).to include("#{UI::Spinner::FRAMES[0]} Working...  9.0 tok/s [STREAM]")
    end
  end

  # Issue #401: a frame wider than the terminal soft-wraps onto extra physical
  # rows that the next frame's "\r\e[2K" cannot clear (it erases only the row
  # the cursor sits on), so the overflow row survives as residue. #fit_line
  # fits one frame to one row by sacrificing segments in SURVIVAL_PRIORITY
  # order: glyph and message are anchors (never dropped), and the long suffix
  # (streamed text + context + rate) is truncated first, then dropped.
  describe '#fit_line (issue #401: priority truncate-then-drop)' do
    def width_of(text)
      Kramdown::ANSI::Width.display_width(text)
    end

    def full_spinner(message: 'Sending to local / ollama', suffix: '🧠 ~12% (160K) ~38.0 tok/s',
                     elapsed: '12s', badge: '[STREAM] [MANUAL]')
      spinner = described_class.new(message, suffix, ui: quiet_console)
      spinner.elapsed = elapsed
      spinner.badge   = badge
      spinner
    end

    it 'returns the frame byte-for-byte when it already fits' do
      spinner = full_spinner
      expect(spinner.fit_line(0, 200)).to eq(spinner.line(0))
    end

    it 'truncates the lowest-priority segment (the suffix), keeping the rest whole' do
      # width chosen so glyph+message+elapsed+badge fit whole and only the
      # suffix does not: the suffix carries the "…" marker and the fit never
      # exceeds the width.
      spinner = full_spinner
      fit = spinner.fit_line(0, 55)
      expect(width_of(fit)).to be <= 55
      expect(fit).to start_with(UI::Spinner::FRAMES[0])
      expect(fit).to include('12s')
      expect(fit).to include('Sending to local / ollama...')
      expect(fit).to end_with('[STREAM] [MANUAL]')
      expect(fit).to include('…')
    end

    it 'drops the lowest-priority segment before a higher one is truncated' do
      spinner = full_spinner
      fit = spinner.fit_line(0, 44)
      expect(width_of(fit)).to eq(44)
      # The suffix (lowest priority) is gone, the marker moved to the badge.
      expect(fit).not_to include('🧠')
      expect(fit).not_to include('160K')
      expect(fit).to include('Sending to local / ollama...')
    end

    it 'keeps only glyph and message once the droppable segments are gone' do
      spinner = full_spinner
      fit = spinner.fit_line(0, 30)
      expect(width_of(fit)).to be <= 30
      expect(fit).to eq("#{UI::Spinner::FRAMES[0]} Sending to local / ollama...")
    end

    # Issue #753: the action-needed marker outranks the message - a dialog a
    # person must answer is the one thing on this line they cannot miss, so the
    # working text is what a narrow terminal gives up first.
    it 'keeps the action-needed marker whole while the message is truncated' do
      spinner = full_spinner(badge: nil, elapsed: nil)
      spinner.alert = '! 1 dialog needs input'
      fit = spinner.fit_line(0, 30)

      expect(width_of(fit)).to be <= 30
      expect(fit).to include('! 1 dialog needs input')
      expect(fit).not_to include('Sending to local / ollama...')
    end

    it 'truncates the message only as the last resort, glyph never dropped' do
      spinner = full_spinner(suffix: nil, elapsed: nil, badge: nil)
      fit = spinner.fit_line(0, 10)
      expect(width_of(fit)).to eq(10)
      expect(fit).to start_with(UI::Spinner::FRAMES[0])
      expect(fit).to end_with('…')
    end

    it 'renders the glyph alone at a one-column width and nothing below it' do
      spinner = full_spinner(suffix: nil, elapsed: nil, badge: nil)
      expect(spinner.fit_line(0, 1)).to eq(UI::Spinner::FRAMES[0])
      expect(spinner.fit_line(0, 0)).to eq('')
    end
  end

  # The width a frame is fitted to comes from #columns= (issue #401). The
  # default nil probes the console the frame is written to; a StringIO sink is
  # not a tty, so it answers nil and frames stay UNFITTED - which is why every
  # render! example above still asserts the full frame byte-for-byte.
  describe '#columns= (issue #401: width wiring for render!)' do
    it 'is nil by default (no fitting through a StringIO console)' do
      spinner = described_class.new('Working', ui: quiet_console)
      expect(spinner.columns).to be_nil

      out = capture('Working', 'x' * 200) do |s|
        s.start
        s.render!
        s.stop
      end
      # The long suffix survives unfitted (the spec console has no width).
      expect(out).to include('x' * 200)
    end

    it 'fits the written frame when a fixed width is injected' do
      out = capture('Working', 'x' * 200) do |s|
        s.columns = 20
        s.start
        s.render!
        s.stop
      end
      frame = out.split("\e[2K").last
      expect(Kramdown::ANSI::Width.display_width(frame)).to be <= 20
    end

    # The auto-detected width is the sink's COLUMN count, not its row count:
    # IO#winsize answers [rows, columns]. Reading index 0 fits frames to the
    # terminal's height - which wastes the width of a wide terminal and, when
    # rows exceed columns, leaves the overflow (and the residue bug) intact.
    it 'fits to the sink winsize columns, not its rows' do
      out = capture_for_sink(rows: 50, columns: 20)
      frame = out.split("\e[2K").last

      expect(Kramdown::ANSI::Width.display_width(frame)).to be <= 20
    end

    it 'fits to columns on a tall narrow sink (rows > columns)' do
      out = capture_for_sink(rows: 90, columns: 40)
      frame = out.split("\e[2K").last

      expect(Kramdown::ANSI::Width.display_width(frame)).to be <= 40
    end

    # A DETECTED width keeps one column free: a frame written into every column
    # makes the terminal wrap the line itself, which lands the next frame's
    # erase on the wrong row (the residue #401 is about). An injected width is
    # exact - the caller (or a spec) already decided it.
    it 'keeps one column free on a detected width' do
      # The frame is far wider than the terminal, so the fit saturates the
      # budget: it lands on exactly 29 (columns - 1), never on column 30.
      out = capture_for_sink(rows: 20, columns: 30)
      frame = out.split("\e[2K").last

      expect(Kramdown::ANSI::Width.display_width(frame)).to eq(29)
    end

    it 're-reads a callable columns every frame (a resize lands on the next frame)' do
      width = 120
      out = capture('Working', 'x' * 200) do |s|
        s.columns = -> { width }
        s.start
        s.render!
        width = 20
        s.render!
        s.stop
      end
      frames = out.split("\e[2K")[1..]

      expect(Kramdown::ANSI::Width.display_width(frames[0])).to be <= 120
      expect(Kramdown::ANSI::Width.display_width(frames[1])).to be <= 20
    end

    # Resizing the terminal mid-turn: the width is re-probed every frame, so
    # each frame is fitted to the terminal it is actually drawn into - a wide
    # frame is never left on screen after the terminal shrinks, and the full
    # frame returns when it widens again.
    it 'refits every frame after a terminal resize' do
      sink    = ResizingSink.new(50, 160)
      spinner = described_class.new('Sending to model', 'x' * 200,
                                    ui: UI::Console.new(stdout: sink))
      spinner.badge = '[STREAM]'
      widths = [160, 60, 30, 60, 160]
      spinner.start
      widths.each do |columns|
        sink.winsize = [50, columns]
        spinner.render!
      end
      spinner.stop

      frames = sink.string.split("\e[2K")[1..]
      widths.each_with_index do |columns, i|
        limit = columns - described_class::RESERVED_COLUMNS
        expect(Kramdown::ANSI::Width.display_width(frames[i])).to be <= limit
      end
    end
  end
end
