# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'json'
require 'tools/file_read_tool'
require 'session_file_cache'

RSpec.describe Tools::FileReadTool do
  # The digest cache is a required collaborator (#682): every tool build gets a
  # fresh, empty one, exactly as the registry builder hands it.
  let(:file_cache) { SessionFileCache.new }

  # Drive the grant dialog without any real I/O: intercept Dialog#show (the
  # tool calls it with ui: nil because tools run on the worker
  # thread) and perform the interaction directly on a StringIO.
  def drive_dialog(*lines)
    stdin  = StringIO.new(lines.join("\n"))
    stdout = StringIO.new
    allow_any_instance_of(UI::Dialog).to receive(:show) do |dialog|
      dialog.perform_direct(ui: UI::Console.new(stdout: stdout, stdin: stdin))
    end
  end

  # The status lines a tool pushes travel as events on the active Worker
  # (single-thread I/O rule): collect them instead of rendering.
  def capture_status
    events = []
    worker = Class.new do
      define_method(:push_event) do |type:, origin: nil, content: nil|
        events << { type: type, origin: origin, content: content }
      end
    end.new
    allow(Worker).to receive(:current).and_return(worker)
    events
  end

  # A file.read tool over a granted temp dir, with an optional byte budget.
  def read_tool(dir, byte_budget: nil)
    list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
    list.add_dir(dir, :r)
    described_class.new(list, file_cache,
                        byte_budget:, logger: Logger.new(File::NULL))
  end

  it 'forwards the user\'s denial note to the model' do
    Dir.mktmpdir do |dir|
      list = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
      tool = described_class.new(list, file_cache, logger: Logger.new(File::NULL))
      # issue #384 ladder for a file at the project root: 1=project, 2=this
      # file, 3=cancel. Cancel picked with a reason attached.
      drive_dialog("3 put tests under lib, not spec\n")

      out = tool.execute('path' => 'secret.txt')
      expect(out).to start_with('error: access denied for')
      expect(out).to include('user\'s note: "put tests under lib, not spec"')
    end
  end

  it 'returns a plain denial when the user cancels without a note' do
    Dir.mktmpdir do |dir|
      list = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
      tool = described_class.new(list, file_cache, logger: Logger.new(File::NULL))
      drive_dialog("3\n") # cancel (issue #384 ladder)

      out = tool.execute('path' => 'secret.txt')
      expect(out).to eq("error: access denied for 'secret.txt'")
    end
  end

  # issue #257: a file on disk can hold bytes that are not valid UTF-8 (or a
  # code page tagged by default_external). Read raw, the string is byte
  # invalid, so the tool's own gsub raises and the returned content breaks
  # the session's JSON.save. Normalizing at the read boundary means the
  # model receives the replacement character instead of a crashed turn.
  describe 'invalid UTF-8 bytes (issue #257)' do
    def bad_bytes
      [0xE2, 0x90].pack('C*').force_encoding(Encoding::UTF_8)
    end

    it 'returns valid UTF-8 for a file containing an undecodable byte' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'sample.txt')
        File.binwrite(path, "line1 ok\nline2 " + bad_bytes + "\n")

        list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        list.add_dir(dir, :r)
        tool = described_class.new(list, file_cache, logger: Logger.new(File::NULL))
        out  = tool.execute('path' => 'sample.txt')

        expect(out.valid_encoding?).to be true
        expect(out).to eq("line1 ok\nline2 ?\n")
        # The content goes straight into the message chain / session save.
        expect { JSON.generate({ 'content' => out }) }.not_to raise_error
      end
    end
  end

  # A large file is read in LINE ranges on request: the model knows line
  # numbers (search and grep report them), no byte offset into a UTF-8 file it
  # could name. The byte budget still bounds every slice.
  describe 'line slices' do
    it 'returns exactly the requested line range' do
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, 'data.txt'),
                      (1..20).map { |i| "line #{i}" }.join("\n") + "\n")
        tool = read_tool(dir)

        out = tool.execute('path' => 'data.txt', 'offset' => 12, 'limit' => 3)

        expect(out).to eq("line 12\nline 13\nline 14\n")
      end
    end

    it 'names the returned range on the status line' do
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, 'data.txt'), "a\nb\nc\n")
        tool = read_tool(dir)
        events = capture_status

        tool.execute('path' => 'data.txt', 'offset' => 2, 'limit' => 2)

        expected = { type: :status_ok, origin: 'file.read',
                     content: 'data.txt (lines 2-3 of 6 bytes)' }
        expect(events).to include(expected)
      end
    end

    it 'reads from the offset to the end when no limit is given' do
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, 'data.txt'), "a\nb\nc\n")
        tool = read_tool(dir)

        out = tool.execute('path' => 'data.txt', 'offset' => 3)

        expect(out).to eq("c\n")
      end
    end

    it 'stops a slice at the byte budget and says so in content and status' do
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, 'data.txt'), "aaaa\nbbbb\ncccc\n")
        tool = read_tool(dir, byte_budget: 12)
        events = capture_status

        out = tool.execute('path' => 'data.txt', 'offset' => 1, 'limit' => 3)

        expect(out).to start_with("aaaa\nbbbb\n")
        expect(out).to include('byte budget: stopped at line 2')
        expect(events.map { |e| e[:content] }.join).to include('lines 1-2 of 15 bytes')
        expect(events.map { |e| e[:type] }).to include(:status_warn)
      end
    end

    it 'reports a line past the end of the file' do
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, 'data.txt'), "a\nb\n")
        tool = read_tool(dir)
        events = capture_status

        out = tool.execute('path' => 'data.txt', 'offset' => 99)

        # The status line is owner-only; the model sees just this string, so the
        # explanation must ride in the result rather than an opaque "".
        expect(out).to eq('error: line 99 is past the end - the file is 4 bytes')
        expect(events.map { |e| e[:content] }.join).to include('line 99 is past the end')
      end
    end

    it 'still returns head+tail when no offset is given' do
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, 'big.txt'), 'x' * 500)
        tool = read_tool(dir, byte_budget: 100)

        out = tool.execute('path' => 'big.txt')

        expect(out).to include('file too large')
        expect(out).to include('read it in slices')
      end
    end

    it 'records the WHOLE file digest, not the slice' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'data.txt')
        File.binwrite(path, "a\nbb\nccc\n")
        tool = read_tool(dir)

        tool.execute('path' => 'data.txt', 'offset' => 2, 'limit' => 1)

        expect(file_cache.digest('data.txt', workdir: dir)).to eq(FileList.sha256(path))
      end
    end
  end
end
