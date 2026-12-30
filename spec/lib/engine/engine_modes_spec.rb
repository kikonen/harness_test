# frozen_string_literal: true

require_relative 'engine_spec_support'

RSpec.describe Engine, 'settings, postures and mode labels' do
  include EngineSpecSupport

  describe '#output_palette (issue #303)' do
    it 'resolves to the default palette when the option is absent' do
      expect(build_engine.settings.output_palette.name).to eq('default')
    end

    it 'resolves a configured name to that palette' do
      expect(build_engine(output_palette: 'basic16').settings.output_palette.name).to eq('basic16')
      expect(build_engine(output_palette: 'none').settings.output_palette.name).to eq('none')
    end

    it 'rejects an unknown name when the creator applies it, before any LLM call' do
      expect { build_engine(output_palette: 'crayola') }
        .to raise_error(EngineError, /unknown output palette/)
    end
  end

  # issue #224 follow-up: the session-level command consent posture
  # (MANUAL / AUTO-APPROVE), set from config and always visible in the spinner
  # via the mode badge.
  describe '#command_safety_auto_approve / mode label (issue #224 follow-up)' do
    it 'defaults to MANUAL when the option is absent' do
      engine = build_engine(command_safety_check: true)

      expect(engine.settings.command_safety_auto_approve).to be(false)
      expect(engine.settings.command_mode_label).to eq('MANUAL')
      expect(engine.settings.command_safety_auto_approve_effective?).to be(false)
    end

    it 'starts in AUTO-APPROVE when the option is set (config default)' do
      engine = build_engine(command_safety_check: true,
                              command_safety_auto_approve: true)

      expect(engine.settings.command_mode_label).to eq('AUTO-APPROVE')
      expect(engine.settings.command_safety_auto_approve_effective?).to be(true)
    end

    it 'labels the posture MANUAL with the check off (issue #221 review)' do
      # The label is always present: with the check off nothing is
      # auto-approved, so the honest label is MANUAL - an empty spinner
      # badge read as "no posture", which is bug 2/3.
      engine = build_engine(command_safety_check: false,
                              command_safety_auto_approve: true)

      expect(engine.settings.command_mode_label).to eq('MANUAL')
      expect(engine.settings.command_safety_auto_approve_effective?).to be(false)
    end

    it 'AUTO-APPROVE is only labeled when the check is on' do
      # command_safety_auto_approve without command_safety_check auto-approves
      # nothing, so the posture label must say MANUAL, not AUTO-APPROVE.
      engine = build_engine(command_safety_check: false,
                              command_safety_auto_approve: true)

      expect(engine.settings.command_mode_label).to eq('MANUAL')
    end

    it 'coerces the setter to a boolean' do
      engine = build_engine(command_safety_check: true)
      engine.settings.command_safety_auto_approve = 'yes'
      expect(engine.settings.command_safety_auto_approve).to be(false)
      engine.settings.command_safety_auto_approve = true
      expect(engine.settings.command_safety_auto_approve).to be(true)
    end
  end

  # issue #221: the YOLO posture (the consent-fatigue fix). Like #224's
  # mode it is a USER-side consent switch (the model cannot turn it on) -
  # but unlike it, YOLO is persisted with the session (SessionManager
  # specs cover the round trip) and it wins over the AUTO-APPROVE/MANUAL
  # pair in the mode label (YOLO means no consent check at all).
  describe '#yolo? / toggle_yolo / mode label (issue #221)' do
    it 'defaults to off' do
      engine = build_engine

      expect(engine.settings.yolo?).to be(false)
    end

    it 'starts ON when the yolo option is set (config initial posture)' do
      engine = build_engine(yolo: true)

      expect(engine.settings.yolo?).to be(true)
      expect(engine.settings.command_mode_label).to eq('YOLO')
    end

    it 'YOLO wins over AUTO-APPROVE / MANUAL in the mode label' do
      engine = build_engine(command_safety_check: true,
                              command_safety_auto_approve: true, yolo: true)

      expect(engine.settings.command_mode_label).to eq('YOLO')
    end

    it 'YOLO keeps its label even with the safety check off' do
      engine = build_engine(command_safety_check: false, yolo: true)

      expect(engine.settings.command_mode_label).to eq('YOLO')
    end

    it 'toggle_yolo flips the posture and returns the new label' do
      engine = build_engine

      expect(engine.settings.toggle_yolo).to eq('YOLO ON')
      expect(engine.settings.yolo?).to be(true)
      expect(engine.settings.toggle_yolo).to eq('YOLO OFF')
      expect(engine.settings.yolo?).to be(false)
    end

    it 'coerces the setter to a boolean (truthy junk stays OFF)' do
      engine = build_engine

      engine.settings.yolo = 'yes'
      expect(engine.settings.yolo?).to be(false)
      engine.settings.yolo = true
      expect(engine.settings.yolo?).to be(true)
    end

    # issue #274: the same posture gates FILE access, so Engine wires its
    # reader into the FileList it was handed. A lambda, not a boolean copy.
    it 'wires the YOLO posture live into the file list' do
      engine = build_engine

      expect(engine.file_list.posture).to be_a Proc
      expect(engine.file_list.readable?('lib/a.rb')).to be(false)

      engine.settings.toggle_yolo
      expect(engine.file_list.readable?('lib/a.rb')).to be(true)
      expect(engine.file_list.writable?('lib/a.rb')).to be(true)
      expect(engine.file_list.deletable?('lib/a.rb')).to be(true)

      engine.settings.toggle_yolo
      expect(engine.file_list.readable?('lib/a.rb')).to be(false)
    end

    it 'leaves the owner space and sensitive paths outside the coverage' do
      engine = build_engine(yolo: true)
      list = engine.file_list

      expect(list.readable?('local/notes.md')).to be(false)
      expect(list.readable?('.git/config')).to be(false)
      expect(list.readable?('.harness/session.json')).to be(false)
      expect(list.readable?('analysis/274/repro.rb')).to be(true)
    end

    it 'wires the session logger as the posture audit logger' do
      engine = build_engine(yolo: true)

      expect(engine.file_list.logger).to equal(engine.logger)
    end

    it 'never stores a grant from the posture (a resume cannot inherit it)' do
      engine = build_engine(yolo: true)
      engine.file_list.readable?('lib/a.rb')

      expect(engine.file_list.accessible_paths[:read]).to eq(
        { files: [], dirs: [], flat_dirs: [] }
      )
    end
  end

  # issue #208: the session is the working chain. When a turn dies mid-loop
  # (connection loss after the LLM answer of round N), every round already
  # made - assistant tool_calls AND tool results - must remain in the
  # SESSION, so /retry resumes from that exact point instead of replaying
  # the prompt from zero. Before this fix the trail lived only in a local
  # dup and was garbage-collected with the failed call.

  describe '#stream? / mode label / toggle (issue #28)' do
    it 'defaults to buffered when the option is absent' do
      engine = build_engine

      expect(engine.settings.stream?).to be(false)
      expect(engine.settings.stream_mode_label).to be_nil
    end

    it 'starts streaming when the option is set (config key)' do
      engine = build_engine(stream: true)

      expect(engine.settings.stream?).to be(true)
      expect(engine.settings.stream_mode_label).to eq('STREAM')
    end

    it 'labels only the non-default posture (buffered gets no spinner tag)' do
      engine = build_engine
      engine.settings.stream = true
      expect(engine.settings.stream_mode_label).to eq('STREAM')

      engine.settings.stream = false
      expect(engine.settings.stream_mode_label).to be_nil
    end

    it 'toggle_stream flips the posture and returns the new label' do
      engine = build_engine

      expect(engine.settings.toggle_stream).to eq('STREAM')
      expect(engine.settings.stream?).to be(true)
      expect(engine.settings.toggle_stream).to be_nil
      expect(engine.settings.stream?).to be(false)
    end

    it 'coerces the setter to a boolean' do
      engine = build_engine
      engine.settings.stream = 'yes'

      expect(engine.settings.stream?).to be(false)
    end
  end

  # issue #359: the planning posture. Advisory by the owner's decision - it
  # gates no tool; it names itself (the [PLAN] badge). Engine state (like
  # stream), not conversation state.
  describe '#plan? / mode label / toggle (issue #359)' do
    it 'defaults to planning off when the option is absent' do
      engine = build_engine

      expect(engine.plan?).to be(false)
      expect(engine.plan_mode_label).to be_nil
    end

    it 'starts planning when the option is set (config key)' do
      engine = build_engine(plan: true)

      expect(engine.plan?).to be(true)
      expect(engine.plan_mode_label).to eq('PLAN')
    end

    it 'labels only the non-default posture (off gets no spinner tag)' do
      engine = build_engine
      engine.plan = true
      expect(engine.plan_mode_label).to eq('PLAN')

      engine.plan = false
      expect(engine.plan_mode_label).to be_nil
    end

    it 'toggle_plan flips the posture and returns the new label' do
      engine = build_engine

      expect(engine.toggle_plan).to eq('PLAN')
      expect(engine.plan?).to be(true)
      expect(engine.toggle_plan).to be_nil
      expect(engine.plan?).to be(false)
    end

    it 'coerces the plan setter to a boolean' do
      engine = build_engine
      engine.plan = 'yes'

      expect(engine.plan?).to be(false)
    end
  end

  # issue #106: the markdown rendering posture. An OUTPUT posture (like the
  # palette, not like stream/plan): it decides how the answer is rendered, so it
  # carries NO spinner badge. Engine state, not conversation state.
  describe '#markdown? / toggle (issue #106)' do
    it 'defaults to markdown off when the option is absent' do
      engine = build_engine

      expect(engine.settings.markdown?).to be(false)
    end

    it 'starts markdown on when the option is set (config key)' do
      engine = build_engine(markdown: true)

      expect(engine.settings.markdown?).to be(true)
    end

    it 'toggle_markdown flips the posture and returns the new state' do
      engine = build_engine

      expect(engine.settings.toggle_markdown).to eq('MARKDOWN ON')
      expect(engine.settings.markdown?).to be(true)
      expect(engine.settings.toggle_markdown).to eq('MARKDOWN OFF')
      expect(engine.settings.markdown?).to be(false)
    end

    it 'coerces the markdown setter to a boolean' do
      engine = build_engine
      engine.settings.markdown = 'yes'

      expect(engine.settings.markdown?).to be(false)

      engine.settings.markdown = true
      expect(engine.settings.markdown?).to be(true)
    end
  end

  # issue #106: the table-width basis. Config-derived for the whole run (read
  # when a worker builds its renderer, like the palette) - NOT a live toggle like
  # the markdown on/off posture. nil = the renderer's default (80% of terminal).
  describe '#markdown_max_width (issue #106)' do
    it 'is nil when the option is absent (the renderer picks 80% of the terminal)' do
      expect(build_engine.settings.markdown_max_width).to be_nil
    end

    it 'reads an explicit column count from options' do
      expect(build_engine(markdown_max_width: 120).settings.markdown_max_width).to eq(120)
    end
  end

end

