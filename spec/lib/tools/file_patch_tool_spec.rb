# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'tools/file_patch_tool'
require 'session_file_cache'

RSpec.describe Tools::FilePatchTool do
  # The digest cache is a required collaborator (#682): a fresh, empty one per
  # example, exactly as the registry builder hands it.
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

  describe '#execute' do
    it 'applies a simple single-hunk patch' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'hello.txt')
        File.write(target, "line1\nline2\nline3\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('hello.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/hello.txt
          +++ b/hello.txt
          @@ -1,3 +1,3 @@
           line1
          -line2
          +line2-changed
           line3
        DIFF

        out = tool.execute('path' => 'hello.txt', 'diff' => diff)
        expect(out).to start_with('ok: applied 1 hunk(s)')
        expect(File.read(target)).to eq("line1\nline2-changed\nline3\n")
      end
    end

    it 'rejects a patch when the file changed externally since the last read' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'hello.txt')
        File.write(target, "line1\nline2\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('hello.txt', :rw)
        file_cache = SessionFileCache.new
        tool    = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        # Seed the cache as if we had just read the file at this state.
        file_cache.record(target, FileList.sha256(target), workdir: dir)

        # External change after our last read.
        File.write(target, "line1\nline2-external\n")

        diff = <<~DIFF
          --- a/hello.txt
          +++ b/hello.txt
          @@ -1,2 +1,2 @@
           line1
          -line2
          +line2-new
        DIFF

        out = tool.execute('path' => 'hello.txt', 'diff' => diff)
        expect(out).to start_with("error: 'hello.txt' has changed externally")
      end
    end

    it 'proceeds after re-reading the file (cache refreshed by file.read)' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'hello.txt')
        File.write(target, "line1\nline2\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('hello.txt', :rw)
        file_cache = SessionFileCache.new
        tool    = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        # Simulate a file.read that records the current digest.
        file_cache.record(target, FileList.sha256(target), workdir: dir)

        diff = <<~DIFF
          --- a/hello.txt
          +++ b/hello.txt
          @@ -1,2 +1,2 @@
           line1
          -line2
          +line2-new
        DIFF

        out = tool.execute('path' => 'hello.txt', 'diff' => diff)
        expect(out).to start_with('ok: applied 1 hunk(s)')
        expect(File.read(target)).to eq("line1\nline2-new\n")
      end
    end

    it 'returns an error when the file does not exist' do
      Dir.mktmpdir do |dir|
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('missing.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        out = tool.execute('path' => 'missing.txt', 'diff' => '@@ -1 +1 @@')
        expect(out).to start_with("error: file 'missing.txt' does not exist")
      end
    end

    it 'returns an error when the diff contains no hunks' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'hello.txt')
        File.write(target, "line1\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('hello.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        out = tool.execute('path' => 'hello.txt', 'diff' => 'no hunks here')
        expect(out).to include('no hunks')
      end
    end

    it 'returns an error when the @@ header is malformed' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'hello.txt')
        File.write(target, "line1\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('hello.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        out = tool.execute('path' => 'hello.txt', 'diff' => "@@ -abc +def @@\n+new")
        expect(out).to start_with('error: could not parse the diff')
      end
    end

    it 'returns a plain denial when write access is denied' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'hello.txt')
        File.write(target, "line1\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))
        # Existing file ladder: 1=project, 2=this file, 3=cancel. Cancel.
        drive_dialog("3\n")

        out = tool.execute('path' => 'hello.txt', 'diff' => '@@ -1 +1 @@\n+new')
        expect(out).to eq("error: access denied for 'hello.txt'")
      end
    end

    it 'applies multiple edits in a single hunk' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'multi.txt')
        File.write(target, "a\nb\nc\nd\ne\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('multi.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/multi.txt
          +++ b/multi.txt
          @@ -1,5 +1,5 @@
          -a
          +A
           b
           c
          -d
          +D
           e
        DIFF

        out = tool.execute('path' => 'multi.txt', 'diff' => diff)
        expect(out).to start_with('ok: applied 1 hunk(s)')
        expect(File.read(target)).to eq("A\nb\nc\nD\ne\n")
      end
    end

    it 'locates the hunk by context even when declared line numbers are off' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'offset.txt')
        File.write(target, "x\ny\nz\nw\nv\nu\nt\ns\nr\nq\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('offset.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        # Declared at line 2 but the actual match is at line 3 (off by one).
        diff = <<~DIFF
          --- a/offset.txt
          +++ b/offset.txt
          @@ -2,3 +2,3 @@
           z
          -w
          +W
           v
        DIFF

        out = tool.execute('path' => 'offset.txt', 'diff' => diff)
        expect(out).to start_with('ok: applied 1 hunk(s)')
        expect(File.read(target)).to eq("x\ny\nz\nW\nv\nu\nt\ns\nr\nq\n")
      end
    end

    it 'keeps the CRLF bytes of a CRLF file (issue #318)' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'crlf.txt')
        File.binwrite(target, "line1\r\nline2\r\nline3\r\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('crlf.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/crlf.txt
          +++ b/crlf.txt
          @@ -1,3 +1,3 @@
           line1
          -line2
          +line2-new
           line3
        DIFF

        out = tool.execute('path' => 'crlf.txt', 'diff' => diff)
        expect(out).to start_with('ok: applied 1 hunk(s)')
        # Asserted on BYTES: File.read translates them and hides the damage.
        expect(File.binread(target)).to eq("line1\r\nline2-new\r\nline3\r\n")
      end
    end

    it 'leaves an LF file as LF bytes (issue #318)' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'lf.txt')
        File.binwrite(target, "line1\nline2\nline3\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('lf.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/lf.txt
          +++ b/lf.txt
          @@ -1,3 +1,3 @@
           line1
          -line2
          +line2-new
           line3
        DIFF

        tool.execute('path' => 'lf.txt', 'diff' => diff)
        expect(File.binread(target)).to eq("line1\nline2-new\nline3\n")
      end
    end

    it 'repairs a doubled CR instead of amplifying it (issue #318)' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'cr.txt')
        File.binwrite(target, "line1\r\r\nline2\r\nline3\r\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('cr.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/cr.txt
          +++ b/cr.txt
          @@ -1,3 +1,3 @@
           line1
          -line2
          +line2-new
           line3
        DIFF

        out = tool.execute('path' => 'cr.txt', 'diff' => diff)
        expect(out).to include('1 bare CR normalized to CRLF')
        expect(File.binread(target)).to eq("line1\r\nline2-new\r\nline3\r\n")
        expect(File.binread(target)).not_to include("\r\r\n")
      end
    end

    it "repairs mixed endings to the file's majority style" do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'mixed.txt')
        File.binwrite(target, "line1\r\nline2\r\nline3\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('mixed.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/mixed.txt
          +++ b/mixed.txt
          @@ -1,3 +1,3 @@
           line1
          -line2
          +line2-new
           line3
        DIFF

        out = tool.execute('path' => 'mixed.txt', 'diff' => diff)
        expect(out).to include('mixed CRLF/LF normalized to CRLF')
        expect(File.binread(target)).to eq("line1\r\nline2-new\r\nline3\r\n")
      end
    end

    it 'keeps a trailing blank line (issue #318)' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'trail.txt')
        File.binwrite(target, "a\nb\n\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('trail.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/trail.txt
          +++ b/trail.txt
          @@ -1,2 +1,2 @@
           a
          -b
          +B
        DIFF

        tool.execute('path' => 'trail.txt', 'diff' => diff)
        expect(File.binread(target)).to eq("a\nB\n\n")
      end
    end

    it 'keeps a missing final newline missing' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'nofin.txt')
        File.binwrite(target, "a\nb")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('nofin.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/nofin.txt
          +++ b/nofin.txt
          @@ -1,2 +1,2 @@
           a
          -b
          +B
        DIFF

        tool.execute('path' => 'nofin.txt', 'diff' => diff)
        expect(File.binread(target)).to eq("a\nB")
      end
    end

    it 'refuses a file whose bytes are not valid UTF-8 instead of raising' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'cp.txt')
        File.binwrite(target, ['a', "\xE4", "b\n"].join.b)
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('cp.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        out = tool.execute('path' => 'cp.txt', 'diff' => "@@ -1,1 +1,1 @@\n-ab\n+AB\n")
        expect(out).to start_with("error: 'cp.txt' is not valid UTF-8")
        expect(File.binread(target)).to eq(['a', "\xE4", "b\n"].join.b)
      end
    end

    it 'returns a diagnostic when the hunk context does not match' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'nomatch.txt')
        File.write(target, "alpha\nbeta\ngamma\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('nomatch.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/nomatch.txt
          +++ b/nomatch.txt
          @@ -1,3 +1,3 @@
           alpha
          -WRONG
          +right
           gamma
        DIFF

        out = tool.execute('path' => 'nomatch.txt', 'diff' => diff)
        expect(out).to start_with('error: hunk at old-line')
        expect(out).to include('did not apply cleanly')
      end
    end

    it 'applies a pure insertion hunk (no deletion lines)' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'insert.txt')
        File.write(target, "top\nbottom\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('insert.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        diff = <<~DIFF
          --- a/insert.txt
          +++ b/insert.txt
          @@ -1,2 +1,3 @@
           top
          +middle
           bottom
        DIFF

        out = tool.execute('path' => 'insert.txt', 'diff' => diff)
        expect(out).to start_with('ok: applied 1 hunk(s)')
        expect(File.read(target)).to eq("top\nmiddle\nbottom\n")
      end
    end

    it 'tolerates blank context lines (leading space omitted by model)' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'blank.txt')
        File.write(target, "a\n\nb\nc\n")
        list   = FileList.new(workdir: dir, logger: Logger.new(File::NULL))
        list.add_file('blank.txt', :rw)
        tool   = described_class.new(list, file_cache, logger: Logger.new(File::NULL))

        # The blank line between "a" and "b" has no leading space (model quirk).
        diff = <<~DIFF
          --- a/blank.txt
          +++ b/blank.txt
          @@ -1,4 +1,4 @@
           a

          -b
          +B
           c
        DIFF

        out = tool.execute('path' => 'blank.txt', 'diff' => diff)
        expect(out).to start_with('ok: applied 1 hunk(s)')
        expect(File.read(target)).to eq("a\n\nB\nc\n")
      end
    end
  end
end
