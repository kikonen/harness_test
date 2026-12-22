# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'commands/dialog_command'

# /dialog: the dialog is a MODE of the main loop, so its header is loop state
# and /dialog re-prints it (and lists what waits behind it). The command itself
# answers nothing - the answer is typed into the loop's one input path.
RSpec.describe Commands::DialogCommand do
  let(:io) { StringIO.new }
  let(:ui) { UI::Console.new(stdout: io) }

  def command(main_loop)
    described_class.new(file_list: nil, ui:, main_loop:)
  end

  it 'asks the loop to re-print the open dialog' do
    main_loop = double('main_loop', dialog_waiting?: true, redraw_dialog: nil)

    command(main_loop).handle('')

    expect(main_loop).to have_received(:redraw_dialog)
    expect(io.string).not_to include('no dialog is open')
  end

  it 'says so when no dialog is open' do
    main_loop = double('main_loop', dialog_waiting?: false, redraw_dialog: nil)

    command(main_loop).handle('')

    expect(main_loop).not_to have_received(:redraw_dialog)
    expect(io.string).to include('no dialog is open')
  end

  # A number names a WAITING dialog: the route from the status line's
  # action-needed marker to a specific ask, in the order /dialog lists them.
  it 'serves the waiting dialog a number names' do
    main_loop = double('main_loop', dialog_waiting?: true, redraw_dialog: nil)
    allow(main_loop).to receive(:serve_dialog).with('2').and_return({ job: 1 })

    command(main_loop).handle('2')

    expect(main_loop).to have_received(:serve_dialog).with('2')
    expect(main_loop).not_to have_received(:redraw_dialog)
  end

  it 'says so when no dialog waits by that number' do
    main_loop = double('main_loop', dialog_waiting?: true, redraw_dialog: nil,
                               serve_dialog: nil)

    command(main_loop).handle('9')

    expect(io.string).to include('no waiting dialog #9')
  end

  it 'refuses an argument that is not a number' do
    main_loop = double('main_loop', dialog_waiting?: true, redraw_dialog: nil)

    command(main_loop).handle('next')

    expect(io.string).to include('/dialog takes the number')
    expect(main_loop).not_to have_received(:redraw_dialog)
  end
end
