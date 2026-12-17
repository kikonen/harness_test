# frozen_string_literal: true

require 'spec_helper'
require 'ui/editor'
require 'stringio'

RSpec.describe UI::Editor do

  let(:logger) { Logger.new(File::NULL) }
  def result_text(r) = r.text
  def result_status(r) = r.status

  describe '#read on a non-tty stream (dumb path)' do
    it 'returns :submitted for a real line' do
      ed = described_class.new(StringIO.new("steer left\n"), logger:)
      r = ed.read
      expect(result_status(r)).to eq(:submitted)
      expect(result_text(r)).to eq('steer left')
    end

    it 'returns :empty for a blank line (bare Enter = no action, T3 design)' do
      ed = described_class.new(StringIO.new("\n"), logger:)
      expect(result_status(ed.read)).to eq(:empty)

      ed2 = described_class.new(StringIO.new("   \n"), logger:)
      expect(result_status(ed2.read)).to eq(:empty)
    end

    it 'returns :eof when the stream is exhausted' do
      ed = described_class.new(StringIO.new, logger:)
      expect(result_status(ed.read)).to eq(:eof)
    end

    it 'ignores the prefill on the dumb path (Reline-only feature)' do
      ed = described_class.new(StringIO.new("real line\n"), logger:)
      r = ed.read(prefill: 'old draft')
      expect(result_text(r)).to eq('real line')
    end

    it 'ignores a custom prompt on the dumb path (no prompt is printed)' do
      ed = described_class.new(StringIO.new("ok\n"), logger:)
      r = ed.read(prompt: '> ')
      expect(result_status(r)).to eq(:submitted)
      expect(result_text(r)).to eq('ok')
    end
  end

  # issue #198 phase 3: the idle prompt's read_multiline on a non-tty stream
  # is a plain one-line read (a pipe has no submit key): backslashes are
  # content, blank line is :empty, exhausted stream is :eof.
  describe '#read_multiline on a non-tty stream' do
    it 'reads one line and keeps backslashes as content' do
      ed = described_class.new(StringIO.new("line with \\\n"), logger:)
      r = ed.read_multiline
      expect(result_status(r)).to eq(:submitted)
      expect(result_text(r)).to eq('line with \\')
    end

    it 'returns :empty for a blank line' do
      expect(described_class.new(StringIO.new("\n"), logger:)
                    .read_multiline.status).to eq(:empty)
    end

    it 'returns :eof when the stream is exhausted' do
      expect(described_class.new(StringIO.new, logger:)
                    .read_multiline.status).to eq(:eof)
    end
  end
  # issue #481: readmultiline must NOT pass rprompt. Reline paints rprompt
  # right-aligned on the first visible row, so a rprompt equal to the left
  # prompt glues a stray copy of 'note> ' to the right edge of the terminal.
  describe 'tty readmultiline (issue #481): no rprompt' do
    it 'calls Reline.readmultiline without a rprompt keyword' do
      ed = described_class.new(StringIO.new, logger:)
      seen = nil
      allow(described_class).to receive(:is_real_tty_stdin?).and_return(true)
      allow(Reline).to receive(:readmultiline) do |*_args, **kwargs|
        seen = kwargs
        "typed note"
      end
      allow(described_class).to receive(:last_read_cancelled?).and_return(false)

      r = ed.read_multiline
      expect(result_status(r)).to eq(:submitted)
      expect(result_text(r)).to eq('typed note')
      expect(seen).not_to have_key(:rprompt)
    end
  end

  describe 'streams without tty? (pipes)' do
    it 'takes the dumb path (pipes have no tty? method behavior we rely on)' do
      reader, writer = IO.pipe
      begin
        ed = described_class.new(reader, logger:)
        expect(ed.send(:tty?)).to be(false)

        writer.puts 'note from a pipe'
        r = ed.read
        expect(result_status(r)).to eq(:submitted)
        expect(result_text(r)).to eq('note from a pipe')
      ensure
        writer.close unless writer.closed?
        reader.close unless reader.closed?
      end
    end
  end

  describe 'install_reline_patches! (idempotent global Reline patch)' do
    it 'installs the LineEditor module once and stays idempotent' do
      described_class.install_reline_patches!
      expect(Reline::LineEditor.ancestors)
        .to include(UI::RelinePatch::EscCancel)

      before = Reline::LineEditor.ancestors.count
      described_class.install_reline_patches!
      expect(Reline::LineEditor.ancestors.count).to eq(before)
    end

    # issue #91: the submit key sequence (Ctrl+Enter / Shift+Enter on
    # Windows, Alt+Enter on most Unix terminals) commits the multiline
    # buffer via Reline's built-in ed_force_submit.
    it 'binds the submit key sequence to :ed_force_submit in emacs mode' do
      described_class.install_reline_patches!
      kb = Reline.core.config.editing_mode
      expect(kb.get(UI::Editor::SUBMIT_KEY_SEQ)).to eq(:ed_force_submit)
      # Plain Enter stays a newline - it never submits at the idle prompt.
      expect(kb.get([13])).to eq(:ed_newline)
    end

    it 'is idempotent for key bindings (no accumulation on re-call)' do
      described_class.install_reline_patches!
      kb = Reline.core.config.editing_mode
      described_class.install_reline_patches!
      expect(kb.get(UI::Editor::SUBMIT_KEY_SEQ)).to eq(:ed_force_submit)
    end

    # issue #198 (remote host via Windows Terminal, ssh / WSL2): CSI
    # Ctrl+Enter ("ESC [ 1 3 ~"), sent for Ctrl+Enter by terminals with an
    # extended keyboard protocol (kitty/kcm), is bound to the submit action.
    it 'binds CSI Ctrl+Enter to :ed_force_submit in emacs mode' do
      described_class.install_reline_patches!
      kb = Reline.core.config.editing_mode
      expect(kb.get(UI::Editor::CSI_CTRL_ENTER_SEQ)).to eq(:ed_force_submit)
    end

    # issue #198 probe finding: on a remote host reached through Windows
    # Terminal (ssh / WSL2) Ctrl+Enter arrives as LF (byte 10) while Enter
    # sends CR - byte 10 is bound to the paste-guarded submit action.
    it 'binds LF (Ctrl+Enter via Windows Terminal) to the guarded submit' do
      described_class.install_reline_patches!
      kb = Reline.core.config.editing_mode
      expect(kb.get([UI::Editor::CTRL_ENTER_LF_BYTE])).to eq(:lf_force_submit)
    end
  end

  describe 'control_key? (shared rule for every intercepted control key)' do
    it 'matches a one-character String by its byte' do
      expect(described_class.control_key?("\a", UI::Editor::CTRL_G_BYTE)).to be(true)
    end

    it 'does NOT match a plain letter String' do
      expect(described_class.control_key?('g', UI::Editor::CTRL_G_BYTE)).to be(false)
    end

    # A pasted block arrives as a String longer than one character whose first
    # byte may happen to be the key's byte; it must not be mistaken for the key.
    it 'does NOT match a multi-character pasted String' do
      expect(described_class.control_key?("\aabc", UI::Editor::CTRL_G_BYTE)).to be(false)
    end

    # Accepting an Integer too only lets a spec fake a key the real terminal
    # never sends; the real path is the String above.
    it 'matches an Integer byte (spec-only shape)' do
      expect(described_class.control_key?(7, UI::Editor::CTRL_G_BYTE)).to be(true)
      expect(described_class.control_key?(97, UI::Editor::CTRL_G_BYTE)).to be(false)
    end
  end

  # Input-handle corruption (the Open3/dup2 family: rubyinstaller2#288,
  # reline#827/#875) surfaces as Errno::EBADF from the terminal layer mid-run.
  # A read must NOT kill the process: retry once after re-attaching $stdin,
  # else answer :eof (the loop's own save-and-quit gesture).
  describe 'stdin-loss recovery (reline EBADF family)' do
    let(:log)    { StringIO.new }
    let(:logger) { Logger.new(log) }
    let(:editor) { described_class.new($stdin, logger:) }

    it 'answers :eof with a note when stdin cannot be re-attached' do
      allow(editor).to receive(:restore_stdin).and_return(false)
      result = editor.send(:with_stdin_recovery) { raise Errno::EBADF }

      expect(result.status).to eq(:eof)
      expect(result.note).to include('EBADF')
      expect(log.string).to include('cannot re-attach')
    end

    it 'retries the read once after a successful re-attach' do
      allow(editor).to receive(:restore_stdin).and_return(true)
      calls = 0
      result = editor.send(:with_stdin_recovery) do
        calls += 1
        raise Errno::EBADF if calls == 1

        described_class::EDITOR_RESULT.new('x', :submitted)
      end

      expect(calls).to eq(2)
      expect(result.status).to eq(:submitted)
      expect(log.string).to include('re-attached CON')
    end

    it 'answers :eof when the retried read is still broken' do
      allow(editor).to receive(:restore_stdin).and_return(true)
      result = editor.send(:with_stdin_recovery) { raise Errno::EBADF }

      expect(result.status).to eq(:eof)
      expect(log.string).to include('still broken after re-attach')
    end

    it 'never re-attaches on a non-Windows host' do
      allow(described_class).to receive(:win_console_host?).and_return(false)

      expect(editor.send(:restore_stdin)).to be false
    end
  end
end
