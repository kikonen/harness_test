# frozen_string_literal: true

require 'spec_helper'
require 'ui/renderer'

RSpec.describe UI::Renderer do
  subject(:renderer) { described_class.new }

  # Display width of a rendered line, ignoring the ANSI runs the palette adds.
  def strip_ansi(line)
    line.gsub(/\e\[[0-9;]*m/, '')
  end

  # The sink-owns-color rule (#466): who a line paints with depends on the SINK,
  # not on the caller. A colored UI::Palette is the stand-in for "the terminal's
  # colors"; "paints nothing" is proven by the returned palette being nil.
  describe '.palette_for (the sink owns the color, issue #466)' do
    let(:colored) { UI::Palette.fetch('default') }
    # A palette-AWARE sink (a UI::Console): answers #palette (nil when it has none).
    def console_sink(palette) = Object.new.tap { |o| o.define_singleton_method(:palette) { palette } }
    # A non-paintable sink (a browser console seam): NO #palette method at all.
    def plain_sink = Object.new
    def settings(palette) = Object.new.tap { |o| o.define_singleton_method(:output_palette) { palette } }

    it 'a non-paintable sink paints NOTHING even when the settings palette is colored' do
      # The whole point: a browser sink borrows no terminal palette, so its
      # lines never carry SGR the browser would show as literal text.
      expect(described_class.palette_for(ui: plain_sink, settings: settings(colored))).to be_nil
    end

    it 'a non-paintable sink paints nothing with no settings either' do
      expect(described_class.palette_for(ui: plain_sink, settings: nil)).to be_nil
    end

    it 'a palette-aware sink with its own palette wins over the settings palette' do
      expect(described_class.palette_for(ui: console_sink(colored),
                                         settings: settings(nil))).to equal(colored)
    end

    it 'a palette-aware sink with no palette falls back to the settings palette (terminal keeps colors)' do
      expect(described_class.palette_for(ui: console_sink(nil),
                                         settings: settings(colored))).to equal(colored)
    end
  end

  describe '#line (labeled roles)' do
    it 'labels a role with its pattern' do
      expect(renderer.line(type: :plan, content: 'read the tool first')).to eq(
        'plan:  read the tool first'
      )
      expect(renderer.line(type: :interstitial, content: 'checking one more site')).to eq(
        'say:   checking one more site'
      )
      expect(renderer.line(type: :tool_plan, content: 'file.read, file.search')).to eq(
        'tools: file.read, file.search'
      )
    end

    it 'labels the two alert roles' do
      expect(renderer.line(type: :error, content: 'auto-save failed')).to eq(
        'error: auto-save failed'
      )
      expect(renderer.line(type: :warn, content: 'compact skipped')).to eq(
        'warn:  compact skipped'
      )
    end

    it 'renders verbatim types exactly as the emitter wrote them' do
      expect(renderer.line(type: :text, content: 'plain command output')).to eq('plain command output')
      expect(renderer.line(type: :rule, content: 'a rule the emitter drew')).to eq('a rule the emitter drew')
    end

    # The harness note types state LABEL + MESSAGE as data; the bracket and the indent are
    # this class's pattern (issue #146: a baked "  [..]" is unreadable to a sink that is not
    # a fixed-width terminal). A bare message takes its label from the event's origin.
    it 'builds the turn_engine note bracket from label and message data' do
      expect(renderer.line(type: :stats, content: { message: '3 iterations' }, origin: 'turn')).to eq(
        '  [turn] 3 iterations'
      )
      expect(renderer.line(type: :compact, content: { message: 'compacting...' }, origin: 'compactor')).to eq(
        '  [compactor] compacting...'
      )
      expect(renderer.line(type: :system, content: { label: 'rules', message: 'reloaded' })).to eq(
        '  [rules] reloaded'
      )
    end

    # A note with no message has nothing a sink could lay out, so it renders nothing.
    it 'renders no line for a turn_engine note with an empty message' do
      expect(renderer.line(type: :compact, content: { message: '' }, origin: 'compactor')).to eq('')
      expect(renderer.line(type: :system, content: '', origin: 'session_manager')).to eq('')
    end

    it 'renders a rule line verbatim and colors it with the palette rule role' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))

      expect(painted.line(type: :rule, content: 'a rule the emitter drew')).to eq(
        "\e[38;5;240ma rule the emitter drew\e[0m"
      )
    end

    it 'announces an unknown type loudly instead of hiding it (issue #146)' do
      expect(renderer.line(type: :brand_new_kind, content: 'text')).to eq('text [untyped:brand_new_kind]')
    end

    it 'accepts a string type (the outbox carries symbols, the buffer is public)' do
      expect(renderer.line(type: 'plan', content: 'x')).to eq('plan:  x')
    end

    it 'never carries the old markers (issue #146)' do
      types = described_class::LABELS.keys + described_class::VERBATIM + described_class::STATUS_TYPES
      lines = types.map { |t| renderer.line(type: t, content: 'body', origin: 'tool') }

      expect(lines).not_to include(a_string_matching(/>>>/))
      expect(lines).not_to include(a_string_matching(/\|\|\|/))
    end
  end

  describe '#line (:step_label) - the iteration boundary' do
    it 'fuses short rules with the number so the step start is visible at a glance' do
      expect(renderer.line(type: :step_label, content: 8)).to eq("#{'-' * 36} step 8 #{'-' * 36}")
    end

    it 'is exactly RULE_WIDTH wide whatever the number is' do
      widths = [1, 9, 10, 99, 100].map do |n|
        renderer.line(type: :step_label, content: n).length
      end

      expect(widths).to all(eq(described_class::RULE_WIDTH))
    end

    it 'gives the odd spare dash to the right side (a wider number)' do
      expect(renderer.line(type: :step_label, content: 12)).to eq(
        "#{'-' * 35} step 12 #{'-' * 36}"
      )
    end

    # The harness emits {number:, calls:}; the renderer owns the "[N]" wording so
    # the rule says how many tool calls the step ran.
    it 'fuses the tool-call count from a {number:, calls:} payload' do
      expect(renderer.line(type: :step_label, content: { number: 8, calls: 2 })).to eq(
        "#{'-' * 34} step 8 [2] #{'-' * 34}"
      )
    end

    it 'is exactly RULE_WIDTH wide with a call count fused in' do
      widths = [{ number: 1, calls: 1 }, { number: 100, calls: 12 }].map do |data|
        renderer.line(type: :step_label, content: data).length
      end

      expect(widths).to all(eq(described_class::RULE_WIDTH))
    end

    # issue #586: the context burned at the step's start is fused into the rule as a bare
    # percentage. tokens/window stay in the payload for the log - printing them here would
    # eat the rule's glanceability.
    it 'fuses the context percentage from a {number:, calls:, context:} payload' do
      data = { number: 8, calls: 2, context: { tokens: 24_000, window: 65_536, pct: 37 } }
      expect(renderer.line(type: :step_label, content: data)).to eq(
        "#{'-' * 32} step 8 [2] 37% #{'-' * 32}"
      )
    end

    it 'is exactly RULE_WIDTH wide with a context percentage fused in' do
      widths = [
        { number: 1, calls: 1, context: { tokens: 0, window: 1000, pct: 0 } },
        { number: 100, calls: 12, context: { tokens: 65_536, window: 65_536, pct: 100 } }
      ].map do |payload|
        renderer.line(type: :step_label, content: payload).length
      end

      expect(widths).to all(eq(described_class::RULE_WIDTH))
    end

    # issue #591: the step number is the job-wide counter that never stops;
    # the CAPPED turn iteration belongs on the rule too, so a long run can be
    # read against the loop limit.
    it 'fuses the capped iteration from an {iteration:} payload' do
      data = {
        number: 1421, calls: 1,
        context: { tokens: 20_000, window: 65_536, pct: 31 },
        iteration: { n: 7, max: 200 }
      }
      expect(renderer.line(type: :step_label, content: data)).to eq(
        "#{'-' * 25} step 1421 [1] 31% iter 7/200 #{'-' * 25}"
      )
    end

    it 'is exactly RULE_WIDTH wide with an iteration fused in' do
      widths = [{ number: 1, iteration: { n: 1, max: 200 } },
                { number: 9999, calls: 9, iteration: { n: 200, max: 200 } }].map do |payload|
        renderer.line(type: :step_label, content: payload).length
      end

      expect(widths).to all(eq(described_class::RULE_WIDTH))
    end
  end

  # The final answer gets the SAME boundary shape as an iteration start, which
  # is what makes it locatable instead of "in between" the turn's lines.
  describe '#line (:response) - the answer boundary' do
    it 'names the role in a full-width fused rule, then the answer as emitted' do
      expect(renderer.line(type: :response, content: 'done')).to eq(
        "#{'-' * 36} model #{'-' * 37}\ndone"
      )
    end

    it 'every boundary rule is exactly RULE_WIDTH wide' do
      widths = [
        renderer.line(type: :response, content: 'x'),
        renderer.line(type: :step_label, content: 1),
        renderer.line(type: :step_label, content: 1234)
      ].map { |line| line.lines.first.chomp.length }

      expect(widths).to all(eq(described_class::RULE_WIDTH))
    end

    it 'non-boundary roles keep their plain label (no rule)' do
      expect(renderer.line(type: :plan, content: 'read the tool')).to eq('plan:  read the tool')
      expect(renderer.line(type: :warn, content: 'x')).to eq('warn:  x')
      expect(renderer.line(type: :error, content: 'x')).to eq('error: x')
    end

    it 'keeps the answer text untouched (own paragraphs and indentation)' do
      answer = "first paragraph\n\n  - indented item\n  - another"
      out = renderer.line(type: :response, content: answer).lines[1..].map(&:chomp)

      expect(out).to eq(answer.split("\n"))
    end
  end

  # issue #474: a structured list/table report. The emitter states the fields
  # (title, kind, columns, items) and the renderer owns the layout, so the
  # durable record and a remote sink carry the fields, not a fused row string.
  describe '#line (:list) - structured list/table (issue #474)' do
    it 'renders a bullet list (1-field: the dash is the renderer layout, not the emitter string)' do
      payload = {
        title: 'Hosts for web.fetch:',
        kind: :bullet,
        columns: [:value],
        items: [{ value: 'api.example.com' }, { value: 'docs.example.org' }],
        footer: [{ text: 'revoke with: /clear hosts', indent: 1 }]
      }
      expect(renderer.line(type: :list, content: payload)).to eq(
        ['Hosts for web.fetch:',
         '  - api.example.com',
         '  - docs.example.org',
         '  revoke with: /clear hosts'].join("\n")
      )
    end

    # The :kv kind: the flat `name - description` row the skills and memory
    # listings share. An optional :annotation rides the row verbatim (the memory
    # listing's " (N chars)" suffix is a FIELD, not a baked-in tail).
    it 'renders a kv list (name - description, flat table)' do
      payload = {
        title: 'Skills (2):',
        kind: :kv,
        columns: %i[name description],
        items: [{ name: 'changelog', description: 'Regenerate the changelog' },
                { name: 'triage', description: 'Sort issues' }],
        footer: ['Show one with: /skills <name>']
      }
      expect(renderer.line(type: :list, content: payload)).to eq(
        ['Skills (2):',
         '  changelog - Regenerate the changelog',
         '  triage - Sort issues',
         'Show one with: /skills <name>'].join("\n")
      )
    end

    it 'appends a kv row\'s optional annotation verbatim (memory size suffix)' do
      payload = {
        kind: :kv,
        columns: %i[name description annotation],
        items: [{ name: 'sized', description: '12345', annotation: ' (5 chars)' }]
      }
      expect(renderer.line(type: :list, content: payload)).to eq('  sized - 12345 (5 chars)')
    end

    # The number is a FIELD the payload carries (issue #474, increment 20: the
    # store listings are tables), so a reordered columns list still reads it by
    # name, and the column width the gem picks decides how it sits. No padded row
    # prefix is baked here - the ordinal is a cell like any other.
    it 'renders a number column as a field, not as a padded row prefix' do
      payload = {
        kind: :table,
        columns: %i[chars number name description],
        items: [{ number: 2, name: 'n', description: 'd', chars: 5 }]
      }
      expect(renderer.line(type: :list, content: payload)).to eq(
        ['| chars | number | name | description |',
         '| ----- | ------ | ---- | ----------- |',
         '| 5 | 2 | n | d |'].join("\n")
      )
    end

    # The :table kind: the payload's columns ARE the schema. The renderer states
    # the fields as a markdown table and hands it to the kramdown renderer
    # (#106's MarkdownRenderer), which owns the column sizing - the padding is not
    # re-invented in the harness. A cell is read BY NAME from the item. A SINK WITH
    # NO PALETTE (a plain console, a spec) gets the raw markdown: itself a
    # readable, re-lay-out-able table, the DATA form #474 keeps in the buffer.
    it 'renders a :table as a markdown table (the data form, no palette)' do
      payload = {
        title: 'Saved sessions (2):',
        kind: :table,
        columns: %i[id saved messages files workdir],
        items: [{ id: 'abc', saved: '2026-01-01 10:00:00', messages: 3, files: 2, workdir: '/work' },
                { id: 'de', saved: '2026-02-01 11:00:00', messages: 12, files: 1, workdir: '/w2' }]
      }
      expect(renderer.line(type: :list, content: payload)).to eq(
        ['Saved sessions (2):',
         '| id | saved | messages | files | workdir |',
         '| -- | ----- | -------- | ----- | ------- |',
         '| abc | 2026-01-01 10:00:00 | 3 | 2 | /work |',
         '| de | 2026-02-01 11:00:00 | 12 | 1 | /w2 |'].join("\n")
      )
    end

    # A colored sink renders the :table through kramdown: a bordered box table,
    # the layout the gem (not the harness) draws. The column widths are the gem's
    # (terminal-dependent), so the pin asserts the table's identity - borders and
    # every field value survive - not its exact column count.
    it 'renders a :table as a kramdown box table when the sink is colored' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))
      payload = {
        kind: :table,
        columns: %i[id saved workdir],
        items: [{ id: 'abc', saved: '2026-01-01 10:00:00', workdir: '/work' }]
      }
      out = painted.line(type: :list, content: payload)
      body = strip_ansi(out)

      expect(out).to include('╭') # kramdown's box border, not raw pipe markdown
      expect(body).to include('id')
      expect(body).to include('2026-01-01')
      expect(body).to include('/work')
      expect(out).not_to include('| -- |') # the raw fallback was not used
    end

    # A multi-paragraph cell is the case kramdown-ansi cannot stack inside one
    # box-table cell (it would collapse the paragraphs). The renderer expands a
    # multi-paragraph item into one row per paragraph, the item's name on its
    # first row only. A single-paragraph item (a plain table like /sessions) is
    # still one row, unchanged.
    it 'expands a multi-paragraph :table cell into one row per paragraph' do
      payload = {
        kind: :table,
        columns: %i[tool description],
        items: [
          { tool: 'blender.exec',
            description: "First paragraph here.\n\nSecond paragraph with `code` spans." },
          { tool: 'blender.run', description: 'Just one line.' }
        ]
      }
      expect(renderer.line(type: :list, content: payload)).to eq(
        ['| tool | description |',
         '| ---- | ----------- |',
         '| blender.exec | First paragraph here. |',
         '|  | Second paragraph with `code` spans. |',
         '| blender.run | Just one line. |'].join("\n")
      )
    end

    # The colored sink renders the same expansion as a box table: the name sits
    # on the item's first row, the continuation row's tool column is blank. The
    # column widths are the gem's (terminal-dependent), so the pin asserts the
    # row structure, not the exact width.
    it 'renders the multi-paragraph expansion as a box table when the sink is colored' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))
      payload = {
        kind: :table,
        columns: %i[tool description],
        items: [{ tool: 'blender.exec', description: "Para one.\n\nPara two." }]
      }
      body = strip_ansi(painted.line(type: :list, content: payload))
      rows = body.lines.map(&:chomp).reject { |l| l.match?(/─/) } # drop the box rules

      expect(body).to include('╭')
      data = rows.reject { |r| r.include?('tool') } # drop the header row too
      tool_cells = data.map { |r| r.split('│')[1].strip } # the tool column, per data row
      expect(tool_cells).to eq(['blender.exec', '']) # name on first row, blank continuation
    end

    # The :table honors the renderer's markdown_max_width basis even with markdown
    # opt-in OFF (the table renderer is built with it, so a configured width -
    # --markdown-width / 'markdown_max_width:' - actually constrains the table
    # instead of being ignored). The cells are wrappable (space-separated), so the
    # gem lays them within the basis. A resolved percentage is capped at the
    # reading maximum, so the default basis at a 176-col terminal is 120 - and an
    # explicit count past the cap is honored as asked, proving the width is read
    # and not defaulted.
    it 'sizes a :table to a configured markdown_max_width (even with markdown off)' do
      desc = "Executes a shell command in the turn_engine working directory. Most " \
             "commands require explicit user confirmation before they run; " \
             "approved prefixes auto-approve. Long prose wraps at 120 but not 176."
      payload = { kind: :table, columns: %i[tool description],
                  items: [{ tool: 'shell.run', description: desc }] }

      allow(Tins::Terminal).to receive(:columns).and_return(176)
      wide = described_class.new(palette: UI::Palette.fetch('default'))
                            .line(type: :list, content: payload)
      capped = described_class.new(palette: UI::Palette.fetch('default'),
                                   markdown_max_width: 120)
                            .line(type: :list, content: payload)

      # Measured: the default percentage (80% of 176 = 140) is capped to the
      # reading maximum 120, so the table lays out inside 120.
      expect(wide.lines.map { |l| strip_ansi(l).rstrip.length }.max).to be <= 120
      expect(capped.lines.map { |l| strip_ansi(l).rstrip.length }.max).to be <= 120
    end

    # An explicit count past the cap is honored as asked (only clamped to the
    # terminal), so a caller who wants a wider table can still get one.
    it 'honors a count past the cap for a table' do
      desc = "Executes a shell command in the turn_engine working directory. Most " \
             "commands require explicit user confirmation before they run; " \
             "approved prefixes auto-approve. Long prose wraps at 120 but not 176."
      payload = { kind: :table, columns: %i[tool description],
                  items: [{ tool: 'shell.run', description: desc }] }

      allow(Tins::Terminal).to receive(:columns).and_return(176)
      lines = described_class.new(palette: UI::Palette.fetch('default'),
                                  markdown_max_width: 140)
                             .line(type: :list, content: payload)
                             .lines.map { |l| strip_ansi(l).rstrip.length }

      expect(lines.max).to be > 120
    end

    it 'leaves the list unpainted with a palette (only the layout moves)' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))
      payload = {
        title: 'X:',
        kind: :bullet,
        columns: [:value],
        items: [{ value: 'a' }]
      }
      expect(painted.line(type: :list, content: payload)).to eq("X:\n  - a")
    end
    # The row is built from NAMED item fields (LIST_KIND_FIELDS), never by reading
    # the columns array by position. A payload that lists its columns in a
    # different ORDER renders the same row; one that omits a required field is a
    # loud diagnostic, not a field-dropping row (#146's "unknown is loud").
    it 'is a loud diagnostic for an unknown kind (never silently bullet-shaped)' do
      out = renderer.line(type: :list, content: { kind: :grid, columns: %i[a b], items: [] })

      known = described_class::LIST_KIND_FIELDS.keys.join(", ")
      expect(out).to eq("  [list-kind:grid] known kinds: #{known}")
    end

    it 'is a loud diagnostic when the columns do not name a kind\'s required fields' do
      # :kv reads name/description; omitting description would drop a field.
      out = renderer.line(type: :list, content: { kind: :kv, columns: %i[name], items: [] })

      expect(out).to eq('  [list-fields:kv] columns must name name, description')
    end

    it 'renders the same row whatever order the columns array lists (no positional read)' do
      payload = { kind: :kv, columns: %i[annotation description name],
                  items: [{ name: 'a', description: 'b', annotation: ' (x)' }] }

      expect(renderer.line(type: :list, content: payload)).to eq('  a - b (x)')
    end

    # The footer's indent is a LEVEL in the data, not baked leading spaces - the
    # renderer turns the level into columns so a variable-width sink (a browser)
    # can map the same level to CSS margin. A plain String is indent 0 verbatim.
    it 'indents a footer line from its LEVEL, not baked spaces' do
      payload = {
        kind: :bullet,
        columns: [:value],
        items: [{ value: 'a' }],
        footer: [
          { text: 'top level', indent: 0 },
          { text: 'revoke with: /clear hosts', indent: 1 },
          { text: 'plain string footer' }
        ]
      }
      expect(renderer.line(type: :list, content: payload)).to eq(
        ['  - a', 'top level', '  revoke with: /clear hosts', 'plain string footer'].join("\n")
      )
    end

    # An empty items list draws a placeholder line, not an empty table (a header
    # and rule with no rows reads as broken). The default is a neutral "(none)";
    # the payload's :empty names it for the emitter's context. This is generic, so
    # any command that hands an empty list to the renderer is covered.
    it 'draws a placeholder for an empty list instead of an empty table' do
      out = renderer.line(
        type: :list,
        content: { title: 'Jobs:', kind: :table, columns: %i[job kind], items: [] }
      )

      expect(out).to eq("Jobs:\n  (none)")
      expect(out).not_to include('| job |') # no header/rule without rows
    end

    it 'names the empty-list placeholder from the payload\'s :empty' do
      out = renderer.line(
        type: :list,
        content: { title: 'Job history:', kind: :table, columns: %i[job kind],
                   items: [], empty: 'no job history' }
      )

      expect(out).to eq("Job history:\n  no job history")
      expect(out).not_to include('| job |')
    end

    # An empty placeholder coexists with the footer the emitter draws beneath it.
    it 'keeps the footer when an empty list shows its placeholder' do
      out = renderer.line(
        type: :list,
        content: { kind: :bullet, columns: [:value], items: [], empty: 'none',
                   footer: ['nothing to see here'] }
      )

      expect(out).to eq("  none\nnothing to see here")
    end

  end

  # issue #106: an opted-in :response is rendered as markdown; the default (off)
  # keeps every answer byte-for-byte as emitted.
  describe '#line (:response) markdown rendering (issue #106)' do
    let(:answer) { "# Title\n\nSome **bold** text." }

    it 'renders the answer as markdown when markdown is on' do
      md = described_class.new(palette: UI::Palette.fetch('default'), markdown: true)
      out = md.line(type: :response, content: answer)

      # The fused rule stays; the body is now ANSI-styled markdown.
      expect(out.lines.first.chomp).to include('model')
      expect(out).to include("\e[1mbold\e[0m")
      expect(out).not_to include('**bold**')
    end

    it 'leaves the answer verbatim when markdown is off (the default)' do
      plain = described_class.new(palette: UI::Palette.fetch('default'))
      out = plain.line(type: :response, content: answer)

      expect(out).to include("**bold**")
      expect(out).not_to include("\e[1mbold")
    end
  end

  # issue #561: #width took its terminal from UI::Width.columns_for (the SINK
  # only). A redirected or closed stdout raises on #winsize, columns_for answers
  # nil, and UI::Width#resolve with a nil terminal RETURNS THE FALLBACK - so
  # RULE_FALLBACK_WIDTH (80) became the rendered width and the 80% rule was never
  # applied, on a 176-column terminal. #width must consult the terminal itself.
  describe '#width (issue #561: the terminal, not the fallback)' do
    # A sink that cannot answer its own width: the real-world shape of a run
    # whose stdout is not a detectable console.
    def blind_console
      io = Object.new
      def io.winsize
        raise Errno::EBADF
      end
      UI::Console.new(stdout: io)
    end

    it 'takes 80% of the terminal when the sink cannot report its width' do
      allow(UI::Width).to receive(:terminal_columns).and_return(176)
      r = described_class.new(ui: blind_console)

      expect(r.width).to eq(120) # 80% of 176 = 140, capped at MAX_PARAGRAPH_WIDTH
      expect(r.note_width).to eq(118)
    end

    it 'uses RULE_FALLBACK_WIDTH only when no terminal can be detected at all' do
      allow(UI::Width).to receive(:terminal_columns).and_return(nil)

      expect(described_class.new.width).to eq(described_class::RULE_FALLBACK_WIDTH)
    end
  end

  # The table-width basis (issue #106) is a CONTENT knob: the boundary chrome
  # stays the fixed RULE_WIDTH whatever it says.
  describe 'markdown_max_width does not move the boundary chrome (issue #106)' do
    it 'keeps the model rule exactly RULE_WIDTH with a wide table basis set' do
      md = described_class.new(palette: UI::Palette.fetch('default'),
                               markdown: true, markdown_max_width: 160)
      rule = md.line(type: :response, content: "a | b\n| - | -\n| 1 | 2").lines.first.chomp

      expect(strip_ansi(rule).length).to eq(described_class::RULE_WIDTH)
    end
  end

  # issue #106: the labeled model-prose lines (plan / say) render as markdown too,
  # with the label on the first line and continuation lines aligned under it.
  describe '#line (MARKDOWN_ROLES) markdown rendering (issue #106)' do
    let(:md) { described_class.new(palette: UI::Palette.fetch('default'), markdown: true) }
    let(:plain) { described_class.new(palette: UI::Palette.fetch('default')) }

    it 'renders a plan line with emphasis when markdown is on' do
      out = md.line(type: :plan, content: 'read then **patch** the file')

      expect(out).to include('plan:  ')
      expect(out).to include("\e[1mpatch\e[0m")
      expect(out).not_to include('**patch**')
    end

    it 'aligns a multi-line plan block under the label' do
      out = md.line(type: :plan, content: "first line\n\n- item one\n- item two")
      lines = out.lines.map(&:chomp)

      expect(lines.first).to include('plan:  ')
      # Continuation lines carry the label-width pad (no ANSI in the pad).
      expect(lines.last).to start_with(' ' * 'plan:  '.length)
    end

    it 'leaves a plan line verbatim when markdown is off (the default)' do
      out = plain.line(type: :plan, content: 'read then **patch** the file')

      expect(out).to eq("\e[34mplan:  read then **patch** the file\e[0m")
    end

    it 'keeps :tool_plan verbatim even when markdown is on (a tool list, not prose)' do
      out = md.line(type: :tool_plan, content: 'file.read, file.search')

      expect(out).to eq("\e[32mtools: file.read, file.search\e[0m")
    end
  end

  describe '#line (status types) - bracket, glyph and gutter' do
    it 'builds the bracket from the ORIGIN and the glyph from the TYPE' do
      expect(renderer.line(type: :status_ok, origin: 'file.read', content: 'lib/foo.rb')).to eq(
        '  [file.read] ✓ lib/foo.rb'
      )
    end

    it 'colors nothing without a palette but still shapes every verdict' do
      rendered = described_class::STATUS_GLYPHS.map do |type, _glyph|
        renderer.line(type: type, origin: 'file.write', content: 'x')
      end

      expect(rendered).to eq(
        ['  [file.write] ✓ x',
         '  [file.write] ✗ x',
         '  [file.write] ⚠ x',
         '  [file.write] ! x',
         '  [file.write] = x',
         '  [file.write] x']
      )
    end

    it 'renders a verdict with no message as a bare bracket' do
      expect(renderer.line(type: :status_fail, origin: 'access', content: '')).to eq('  [access] ✗')
    end

    it 'a multi-line message gets a gutter on every continuation line' do
      out = renderer.line(type: :status_ok, origin: 'shell.run',
                          content: "cd app && ruby -e '\nputs 1\n'\n")

      expect(out.lines.map(&:chomp)).to eq(
        ["  [shell.run] ✓ cd app && ruby -e '",
         '  | puts 1',
         "  | '",
         '  ' + ('-' * 12)]
      )
    end

    it 'closes a multi-line entry with a short rule so its end is visible' do
      out = renderer.line(type: :status_info, origin: 'git.diff', content: "a\nb").lines.last.chomp

      expect(out).to eq('  ' + ('-' * 12))
    end

    it 'a single-line entry gets NO gutter and NO rule' do
      out = renderer.line(type: :status_ok, origin: 'file.read', content: 'a').lines

      expect(out.size).to eq(1)
      expect(out.first).not_to include('|')
      expect(out.first).not_to include('--')
    end
  end

  # The bracketed ack and kind roles: the RENDERER owns the [ ... ] shape so
  # the emitter stops baking it into the string (#146). Unpainted - the badge
  # and the kind keep the terminal's own color (see ACK_TYPES in the renderer).
  describe '#line (:ack / :kind) - bracketed acks (issue #466)' do
    it 'wraps a badge in brackets from the content alone (:ack)' do
      expect(renderer.line(type: :ack, content: 'YOLO ON')).to eq('  [YOLO ON]')
      expect(renderer.line(type: :ack, content: 'markdown: ON')).to eq('  [markdown: ON]')
      expect(renderer.line(type: :ack, content: 'BUFFERED')).to eq('  [BUFFERED]')
    end

    it 'names a KIND in brackets and puts the message after it (:kind)' do
      expect(renderer.line(type: :kind, origin: 'LLM error', content: 'rate limited')).to eq(
        '  [LLM error] rate limited'
      )
      expect(renderer.line(type: :kind, origin: 'palette: default',
                           content: '(unchanged)')).to eq('  [palette: default] (unchanged)')
    end

    it 'falls back to the content as the bracket name when no origin is given' do
      expect(renderer.line(type: :kind, content: 'no origin')).to eq('  [no origin] no origin')
    end

    it 'leaves both roles unpainted with a palette (terminal color, not SGR)' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))

      expect(painted.line(type: :ack, content: 'YOLO ON')).to eq('  [YOLO ON]')
      expect(painted.line(type: :kind, origin: 'tool loop', content: 'x')).to eq('  [tool loop] x')
    end
  end

  # TurnEngine explanatory prose (a command report body): the renderer re-wraps a
  # single unwrapped paragraph to a FIXED width and indents every line, so the
  # wrap is the renderer's, not baked into the emitted string (#470). Unpainted.
  describe '#line (:note) - wrapped prose paragraphs (issue #470)' do
    it 'indents a short paragraph onto one line' do
      expect(renderer.line(type: :note, content: 'Saved with the session (resume keeps it).')).to eq(
        '  Saved with the session (resume keeps it).'
      )
    end

    it 're-wraps a long paragraph and indents every continuation line' do
      # An explicit max_width makes the shape width-independent: a paragraph
      # pinned against the developer's own terminal would pass here and fail in
      # CI (or on a 176-column box), because the resolved width is the SINK's.
      narrow = described_class.new(markdown_max_width: 60)
      out = narrow.line(
        type: :note,
        content: 'Responses are buffered: the whole answer arrives before it is ' \
                 'printed (the full retry policy applies).'
      )
      lines = out.split("\n")

      expect(lines).to eq(
        ['  Responses are buffered: the whole answer arrives before it',
         '  is printed (the full retry policy applies).']
      )
      expect(lines).to all(satisfy { |l| l.length <= 60 })
    end

    it 'gives a word wider than the wrap its own line (never split mid-word)' do
      long = 'short wordssupercalifragilisticexpialidociousandthensome more text here'
      out = renderer.line(type: :note, content: long)
      expect(out).to eq('  ' + long)
    end

    it 'leaves the paragraph unpainted with a palette (only the wrap moves)' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))

      expect(painted.line(type: :note, content: 'Saved with the session.')).to eq('  Saved with the session.')
    end
  end

  # issue #561: a steering note was emitted as TWO puts - a fixed-width :kind ack
  # above a body wrapped to note_width - so ack and body were never one block.
  # :ack_note renders them together, keeping the badge word and wrapping the body
  # exactly as :note does (per typed line: a note can carry a code snippet, whose
  # line breaks must survive).
  describe '#line (:ack_note) - an ack with a paragraph body (issue #561)' do
    it 'is one block: the ack line, then the body at the note indent' do
      out = renderer.line(type: :ack_note, content: 'steer left',
                          origin: 'note', ack: 'got it')

      expect(out).to eq("  [note] got it\n  steer left")
    end

    it 'wraps a multi-line body the way :note wraps it' do
      body = "line one\nline two"
      out  = renderer.line(type: :ack_note, content: body, origin: 'note', ack: 'got it')
      note = renderer.line(type: :note, content: body)

      expect(out.split("\n")).to eq(['  [note] got it'] + note.split("\n"))
    end

    it 'is labeled and unpainted (only the wrap and the bracket move)' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))

      expect(painted.labeled?(:ack_note)).to eq(true)
      expect(painted.line(type: :ack_note, content: 'x', origin: 'note', ack: 'got it'))
        .to eq("  [note] got it\n  x")
    end
  end

  # issue #474: a store body (plan / memory / skill) is RAW markdown. The emitter
  # states the role and the stored text; the renderer renders it, so the markers are
  # consumed by the render instead of printed - the three-copies bug the design doc
  # left for a follow-up. With no palette there is no kramdown, so the text comes
  # back as stored (a plain console, a spec double).
  describe '#line (:body) - a store body rendered from raw markdown (issue #474)' do
    it 'returns the text as stored when the sink has no palette to render with' do
      expect(renderer.line(type: :body, content: '# Title')).to eq('# Title')
    end

    it 'renders the markdown so the markers are consumed, not printed' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))
      out = painted.line(type: :body, content: '# Title' + "\n\nRun **bin/rspec** first.")

      expect(out).to include("\e[")
      expect(out).to include('Title')
      expect(out).not_to include('# Title')
      expect(out).not_to include('**bin/rspec**')
    end

    # kramdown closes its last block with a blank line; the render is trimmed to the
    # single newline the sink writes, so a body ends like the file it was read from.
    it 'trims the render to one trailing newline' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))

      expect(painted.line(type: :body, content: "step one\nstep two\n")).to eq("step one\nstep two")
    end
  end

  # issue #474, increment 23: the blank line between entries is a ROLE, so the
  # spacing around a report belongs to the renderer. An emitter that writes the
  # blank straight to the sink leaves a record another sink cannot re-lay out.
  describe '#line (:gap) - the blank line the renderer owns (issue #474)' do
    it 'renders an empty line for the gap role' do
      expect(renderer.line(type: :gap, content: '')).to eq('')
    end

    it 'renders an empty line whatever content the gap is handed' do
      expect(renderer.line(type: :gap, content: 'ignored')).to eq('')
    end

    # The role must be labeled so a record of it is a pattern the renderer owns,
    # not verbatim text a replay would print as-is.
    it 'is a role the renderer patterns' do
      expect(renderer.labeled?(:gap)).to eq(true)
    end
  end

  # issue #485: a labeled prose line (plan / say) spilled past the terminal as
  # one long unwrapped line when markdown was OFF. The default path now wraps to
  # the fixed RULE_WIDTH minus the label and aligns continuations under the
  # label (the markdown-on path already did this; the buffer still holds the raw
  # content so a browser re-wraps). A fitting line stays byte-identical.
  describe '#line (plan / say wrap when markdown is off, issue #485)' do
    it 'wraps a long plan to the fixed width, label-aligned continuation' do
      content = 'Now the bad-arg tests already assert usage. But the old def ' \
                'usage printed combined forms; the new render_inline prints them ' \
                'separately, which a spec only asserts as a substring.'
      out   = renderer.line(type: :plan, content: content)
      lines = out.lines.map(&:chomp)

      expect(lines.size).to be > 1
      expect(lines.first).to start_with('plan:  ')
      # Continuation lines carry the label-width pad (no ANSI in the pad).
      expect(lines[1]).to start_with(' ' * 'plan:  '.length)
      # No rendered line exceeds RULE_WIDTH whatever the terminal is.
      expect(lines).to all(satisfy { |l| strip_ansi(l).length <= described_class::RULE_WIDTH })
    end

    it 'wraps a long say line the same way' do
      content = 'Checking one more site before answering, because a long interim ' \
                'note also spilled as a single long line before this fix landed.'
      lines = renderer.line(type: :interstitial, content: content).lines.map(&:chomp)

      expect(lines.size).to be > 1
      expect(lines[1]).to start_with(' ' * 'say:   '.length)
      expect(lines).to all(satisfy { |l| strip_ansi(l).length <= described_class::RULE_WIDTH })
    end

    it 'leaves a plan/say line that fits on one line byte-identical' do
      expect(renderer.line(type: :plan, content: 'read the tool first')).to eq('plan:  read the tool first')
      expect(renderer.line(type: :interstitial, content: 'checking one more site')).to eq(
        'say:   checking one more site'
      )
    end

    it 'keeps coloring on every wrapped line (label run + body runs, no bleed)' do
      painted = described_class.new(palette: UI::Palette.fetch('default'))
      content = 'wrap this long plan line so it becomes two colored runs that ' \
                'each reset, proving the wrap does not drop the role color'
      out = painted.line(type: :plan, content: content)
      lines = out.lines.map(&:chomp)

      expect(lines.size).to be > 1
      expect(lines).to all(end_with("\e[0m"))
      expect(out).not_to include("\e[0m\e[0m")
    end
  end

  # issue #784: the reasoning display posture - the ceiling on the WRAPPED lines
  # ONE plan: entry may take (nil = all, the default; 0 = none). The cap lives in
  # the renderer, so the console, /replay and the resume redraw - which all draw
  # through #line - obey one posture, and the stored entry stays whole.
  describe '#line (reasoning display posture, issue #784)' do
    # 12 short lines: each is its own wrapped line at RULE_WIDTH, no width games.
    let(:long_plan) { (1..12).map { |i| "thinking line #{i}" }.join("\n") }
    let(:marker) { format(described_class::REASONING_MARKER, 9) }

    def capped(count) = described_class.new(reasoning_lines: count)

    it 'caps the entry at n lines, head and tail, the marker inside the ceiling' do
      lines = capped(4).line(type: :plan, content: long_plan).lines.map(&:chomp)

      expect(lines).to eq(
        [
          'plan:  thinking line 1',
          (' ' * 'plan:  '.length) + 'thinking line 2',
          (' ' * 'plan:  '.length) + marker,
          (' ' * 'plan:  '.length) + 'thinking line 12'
        ]
      )
    end

    it 'draws nothing at a cap of 0 (the entry stays recorded)' do
      expect(capped(0).line(type: :plan, content: long_plan)).to eq('')
      expect(capped(0).line(type: 'plan', content: 'x')).to eq('')
    end

    it 'draws the entry in full when there is no cap (the default)' do
      lines = renderer.line(type: :plan, content: long_plan).lines.map(&:chomp)

      expect(lines.size).to eq(12)
      expect(lines.join("\n")).not_to include('reasoning lines omitted')
    end

    it 'leaves an entry that fits under the cap untouched' do
      content = (1..4).map { |i| "thinking line #{i}" }.join("\n")

      expect(capped(4).line(type: :plan, content: content))
        .to eq(renderer.line(type: :plan, content: content))
    end

    it 'caps the markdown path too, never past the ceiling' do
      content  = (1..12).map { |i| "thinking line #{i}" }.join("\n\n")
      md       = described_class.new(palette: UI::Palette.fetch('default'),
                                     markdown: true, reasoning_lines: 4)
      uncapped = described_class.new(palette: UI::Palette.fetch('default'), markdown: true)
      out      = md.line(type: :plan, content: content)

      expect(uncapped.line(type: :plan, content: content).lines.size).to be > 4
      expect(out.lines.size).to be <= 4
      expect(out).to include('reasoning lines omitted')
      expect(out).not_to include('thinking line 7')
    end

    it 'leaves every other role uncapped' do
      out = capped(4).line(type: :interstitial, content: long_plan)

      expect(out.lines.size).to eq(12)
    end
  end

  describe '#labeled?' do
    it 'is true for a role the renderer patterns' do
      expect(renderer.labeled?(:plan)).to eq(true)
      expect(renderer.labeled?(:response)).to eq(true)
    end

    it 'is true for the status types (the renderer owns their bracket)' do
      expect(described_class::STATUS_TYPES).to all(satisfy { |t| renderer.labeled?(t) })
    end

    it 'is true for the ack roles (the renderer owns their bracket too)' do
      expect(renderer.labeled?(:ack)).to eq(true)
      expect(renderer.labeled?(:kind)).to eq(true)
    end

    it 'is true for the note role (the renderer owns its wrap and indent)' do
      expect(renderer.labeled?(:note)).to eq(true)
    end

    it 'is true for the list role (the renderer owns its layout)' do
      expect(renderer.labeled?(:list)).to eq(true)
    end

    it 'is true for the body role (the renderer owns its render)' do
      expect(renderer.labeled?(:body)).to eq(true)
    end

    it 'is false for verbatim types and for the spinner' do
      expect(renderer.labeled?(:text)).to eq(false)
      expect(renderer.labeled?(:spinner_detail)).to eq(false)
      expect(renderer.labeled?(:rule)).to eq(false)
    end

    it 'is false for an unknown type (there is no pattern to check)' do
      expect(renderer.labeled?(:nope)).to eq(false)
    end
  end

  describe 'with a palette (issue #303)' do
    subject(:painted) do
      described_class.new(palette: UI::Palette.fetch('default'))
    end

    it 'labels and colors the same line' do
      expect(painted.line(type: :plan, content: 'read the tool')).to eq(
        "\e[34mplan:  read the tool\e[0m"
      )
    end

    it 'leaves a role the palette does not color in the terminal color' do
      # :response is a BOUNDARY role: the rule is gray and the answer text stays
      # in the terminal's own color (the palette colors no :response role).
      expect(painted.line(type: :response, content: 'done')).to eq(
        "\e[38;5;240m#{'-' * 36} \e[0mmodel\e[38;5;240m #{'-' * 37}\e[0m\ndone"
      )
    end

    it 'colors verbatim roles the palette names (stats and system notes)' do
      # The note types are painted with the TYPE's role, bracket included, exactly as
      # they were while they were VERBATIM - only the bracket's origin moved here.
      expect(painted.line(type: :stats, content: { message: '3 iterations' }, origin: 'turn')).to eq(
        "\e[38;5;240m  [turn] 3 iterations\e[0m"
      )
    end

    it 'paints the step number in its own hue with gray rules around it' do
      expect(painted.line(type: :step_label, content: 3)).to eq(
        "\e[38;5;240m#{'-' * 36} \e[0m\e[36mstep 3\e[0m\e[38;5;240m #{'-' * 36}\e[0m"
      )
    end

    it 'paints the bracket gray and the message in the verdict color' do
      expect(painted.line(type: :status_fail, origin: 'file.read', content: 'not found')).to eq(
        "\e[38;5;240m  [file.read]\e[0m\e[31m ✗ not found\e[0m"
      )
    end

    it 'gutter and rule are recessive (gray), the message carries the hue' do
      out = painted.line(type: :status_ok, origin: 'shell.run', content: "a\nb")

      expect(out).to eq(
        [
          "\e[38;5;240m  [shell.run]\e[0m\e[32m ✓ a\e[0m",
          "\e[38;5;240m  |\e[0m\e[32m b\e[0m",
          "\e[38;5;240m  #{'-' * 12}\e[0m"
        ].join("\n")
      )
    end

    it 'leaves a status_info message in the terminal color with a gray bracket' do
      expect(painted.line(type: :status_info, origin: 'tools.list', content: '12 tool(s)')).to eq(
        "\e[38;5;240m  [tools.list]\e[0m 12 tool(s)"
      )
    end

    it 'never bleeds a color past the line it painted' do
      lines = %i[plan error warn step_label status_ok status_fail].map do |t|
        painted.line(type: t, content: 'x', origin: 'tool')
      end

      expect(lines).to all(end_with("\e[0m"))
      expect(lines.join("\n")).not_to include("\e[0m\e[0m")
    end
  end
end
