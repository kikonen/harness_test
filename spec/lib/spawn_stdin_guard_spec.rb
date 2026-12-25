# frozen_string_literal: true

require 'spec_helper'

# A child the harness spawns without `in:` keeps the parent's fd 0, and under
# ACP that fd IS the protocol's wire (Acp::Connection#run reads $stdin): such a
# child can read JSON-RPC frames the connection never sees, desyncing the wire
# with no error on either side (#837). `in: File::NULL` gives a non-interactive
# child an immediate EOF instead, which is what it should see.
#
# The scan reads lib/ as text. Open3.capture2/3 are NOT call sites: open3.rb
# defaults stdin_data to '', so the child's stdin is a pipe closed at once -
# which is why git_runner.rb needs no `in:`.

# The scan's inputs sit at TOP LEVEL, not inside the example group: a constant
# written in a block still lands in the enclosing scope, so putting it there
# only hides where it goes (Lint/ConstantDefinitionInBlock).
LIB = File.expand_path('../../lib', __dir__)

CALL = /(?<![\w])(?:\w+[.:])?(?:system|spawn|exec|popen\d?)\s*\(/

# The one child that must KEEP fd 0, by lib/ path and why. The map is exact:
# a new site fails the suite until its author decides, not forgets.
KEEPS_STDIN = {
  'ui/external_editor.rb' => 'a terminal editor needs the terminal, and under ' \
                             'ACP none is ever built: #run returns into run_acp ' \
                             'before UI::Editor is configured'
}.freeze

RSpec.describe 'a spawned child closes its own stdin' do
  # Every call in `source` whose arguments never mention `in:`.
  def offenders(source)
    found = []
    position = 0
    while (match = CALL.match(source, position))
      position = match.end(0)
      next if commented?(source, match.begin(0))

      finish = balanced_end(source, match.end(0) - 1)
      position = finish
      text = source[match.begin(0)...finish]
      found << text unless text.match?(/\bin:\s/)
    end
    found
  end

  # A '#' before the call on its own line: a comment, not a call.
  def commented?(source, position)
    start = position.zero? ? 0 : source.rindex("\n", position - 1).to_i
    source[start...position].include?('#')
  end

  # The index just past the ')' closing the '(' at `open`, so a call spread over
  # several lines is read as one text.
  def balanced_end(source, open)
    depth = 1
    index = open + 1
    while index < source.length && depth.positive?
      depth += 1 if source[index] == '('
      depth -= 1 if source[index] == ')'
      index += 1
    end
    index
  end

  def lib_files
    Dir.glob(File.join(LIB, '**', '*.rb'))
  end

  def relative(path)
    path.delete_prefix(LIB + File::SEPARATOR)
  end

  it 'names every call site in lib/ that leaves stdin open' do
    open_sites = lib_files.flat_map do |path|
      next [] if KEEPS_STDIN.key?(relative(path))

      offenders(File.read(path)).map { |text| "#{relative(path)}: #{text.strip}" }
    end

    expect(open_sites).to eq([])
  end

  # A scan that finds nothing passes every assertion above, so name the files it
  # does find. The audit's other two sites now pass `in:`; the one genuine
  # open-stdin call left is exactly the file KEEPS_STDIN exempts, so this both
  # proves the scan reads real files and earns the exemption.
  it 'finds the one genuine open-stdin site, which the exemption covers' do
    genuine = lib_files.filter_map do |path|
      relative(path) unless offenders(File.read(path)).empty?
    end

    expect(genuine).to eq(['ui/external_editor.rb'])
  end

  it 'flags a call with no in: and passes one with it, across lines' do
    expect(offenders('system("bundle", "lock")')).to eq(['system("bundle", "lock")'])
    expect(offenders(<<~RUBY)).to eq([])
      system(
        "bundle",
        in: File::NULL)
    RUBY
  end

  it 'does not read a commented-out call as a site' do
    expect(offenders('# system("bundle", "lock")')).to eq([])
  end
end