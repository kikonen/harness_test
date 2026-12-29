# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'tmpdir'
require 'tools/file_search_tool'

RSpec.describe Tools::FileSearchTool do
  # issue #257: the content read from disk is the read boundary. A file whose
  # bytes are not valid UTF-8 made the tool's own split / regex match raise
  # (String#split and Regexp#match? both raise ArgumentError on invalid
  # bytes), and the matched lines that reach the LLM - and the session JSON
  # save - carried the same byte. Normalizing first makes the whole path safe.
  describe 'invalid UTF-8 bytes (issue #257)' do
    def bad_bytes
      [0xE2, 0x90].pack('C*').force_encoding(Encoding::UTF_8)
    end

    it 'matches a line containing an undecodable byte without raising' do
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, 'sample.txt'), "line1 ok\nline2 " + bad_bytes + "\n")

        list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        list.add_dir(dir, :r)

        # Control: the raw read is what the tool's split/regex used to choke on.
        raw = File.read(File.join(dir, 'sample.txt'))
        expect(raw.valid_encoding?).to be false
        expect { raw.split("\n") }.to raise_error(StandardError)

        out = described_class.new(list, logger: Logger.new(File::NULL)).execute('pattern' => 'line2')
        expect(out).to eq('sample.txt:2: line2 ?')
        expect(out.valid_encoding?).to be true
        expect { JSON.generate({ 'result' => out }) }.not_to raise_error
      end
    end

    it 'still skips genuinely binary content (the NUL check runs on raw bytes)' do
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, 'bin.dat'), [0xE2, 0x90, 0x00, 0x61].pack('C*'))

        list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        list.add_dir(dir, :r)

        expect(described_class.new(list, logger: Logger.new(File::NULL)).execute('pattern' => 'a'))
          .to eq('no matches for /a/')
      end
    end
  end

  # issue #346: an INVALID pattern is not the same as an empty one, and the tool
  # already had a usage line for the empty case. Letting RegexpError escape meant
  # the model saw TurnEngine#execute_tool_call's generic "error: <message>" -
  # indistinguishable from an engine failure, so it retried the same pattern.
  describe 'invalid pattern (issue #346)' do
    def tool_for(dir)
      list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
      list.add_dir(dir, :r)
      described_class.new(list, logger: Logger.new(File::NULL))
    end

    it 'returns its own error for an unmatched paren instead of raising' do
      Dir.mktmpdir do |dir|
        out = tool_for(dir).execute('pattern' => '(')

        expect(out).to start_with('error: invalid pattern "("')
        # The pattern is named, so the model can see WHICH input was rejected.
        expect(out).to include('unmatched parenthesis')
        expect(out).to include('Ruby regex syntax')
      end
    end

    it 'returns its own error for a bad character class' do
      Dir.mktmpdir do |dir|
        out = tool_for(dir).execute('pattern' => '[z-a]')

        expect(out).to start_with('error: invalid pattern "[z-a]"')
        expect(out).to include('empty range in char class')
      end
    end

    it 'does not reach the file walk when the pattern is invalid' do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, 'sample.txt'), "match me\n")
        tool = tool_for(dir)
        # Dir.glob is what the search half does; it must never run for a bad
        # pattern (the error is a validation answer, not a failed search).
        expect(Dir).not_to receive(:glob)

        expect(tool.execute('pattern' => '(')).to start_with('error: invalid pattern')
      end
    end

    it 'still searches normally for a valid pattern' do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, 'sample.txt'), "match me\n")

        expect(tool_for(dir).execute('pattern' => 'match')).to eq('sample.txt:1: match me')
      end
    end
  end

  # issue #152: the directory a search asks READ on used to be cut out of the
  # glob STRING at the first '*', so a brace glob named a directory that does
  # not exist ('{README.md,lib/commands/*}' -> '{README.md,lib/commands').
  describe 'the base directory of a brace glob (issue #152)' do
    def build(dir)
      FileUtils.mkdir_p(File.join(dir, 'lib/commands'))
      File.write(File.join(dir, 'README.md'), "needle in readme\n")
      File.write(File.join(dir, 'lib/commands/clear.rb'), "needle in command\n")
    end

    def title_of(out)
      out[/Access requested \(read access\): (.*)$/, 1]
    end

    it 'asks for the working directory rather than a brace-shaped one' do
      Dir.mktmpdir do |dir|
        build(dir)
        stdin  = StringIO.new("1\n")
        stdout = StringIO.new
        allow_any_instance_of(UI::Dialog).to receive(:show) do |dialog|
          dialog.perform_direct(ui: UI::Console.new(stdout:, stdin:))
        end

        # 1 = the project-wide option of the #384 ladder.
        out = described_class.new(FileList.new([], workdir: dir, logger: Logger.new(File::NULL)), logger: Logger.new(File::NULL))
                             .execute('pattern' => 'needle',
                                      'glob' => '{README.md,lib/commands/*}')

        expect(title_of(stdout.string)).to eq('.')
        expect(out).to include('README.md:1: needle in readme')
      end
    end
  end
end
