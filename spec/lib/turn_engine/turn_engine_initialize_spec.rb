# frozen_string_literal: true

require_relative 'turn_engine_spec_support'

RSpec.describe TurnEngine, 'startup and construction (issue #276)' do
  include TurnEngineSpecSupport

  describe '#initialize logger (issue #276)' do
    it 'has a real logger from #initialize on every path' do
      fresh  = build_turn_engine
      resume = build_turn_engine(session_id: 'f7931611-30b4-4b4b-aec6-f7083ef2942a')

      [fresh, resume].each do |turn_engine|
        expect(turn_engine.logger).to be_a(Logger)
        expect(turn_engine.instance_variable_get(:@logger)).to be_a(Logger)
      end
    end

    it 'logs under the id it was given, not under a fresh random one' do
      id      = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      turn_engine = build_turn_engine(session_id: id)
      turn_engine.logger.info('startup line')

      expect(turn_engine.locator.session_id).to eq(id)
      expect(File.read(turn_engine.locator.session_log_path)).to include('startup line')
      # #555: a run that saved nothing mints no session dir (the log lives
      # outside sessions/), so #123's throwaway dir cannot appear at all.
      expect(saved_session_ids).to eq([])
    end

    it 'gives the LLM client the real logger, never a placeholder' do
      turn_engine = build_turn_engine(auto_save: false, verbose: false)

      expect(turn_engine.client.backend.logger).to equal(turn_engine.logger)
    end

    # The log path itself is SessionLocator's (spec/lib/session_locator_spec.rb);
    # what construction owns is that the injected logger's file exists from
    # #initialize on, with nothing asked for first (issue #276).
    it 'writes the injected logger at its per-session path (issue #113)' do
      turn_engine = build_turn_engine

      expect(turn_engine.logger).to be_a(Logger)
      expect(File.file?(turn_engine.locator.session_log_path)).to be true
    end

    it 'never writes the legacy shared .harness/context.log' do
      turn_engine = build_turn_engine
      turn_engine.logger.info('per-session only')

      expect(File.exist?(File.join(workdir, TurnEngine::HARNESS_DIR, 'context.log'))).to be false
    end

    it 'logs the first request without any lazy path running' do
      # The #270 failure shape, asserted against the real fix: the backend
      # logs on the first attempt of every request, and the logger it holds
      # is the one built at construction.
      turn_engine = build_turn_engine(auto_save: false, verbose: false,
                              base_url: 'http://127.0.0.1:1/v1', api: :openai,
                              retry_count: 1, retry_delay: 0)

      # Port 1: nothing listens. The request fails on connect, but only AFTER
      # the backend has logged its attempt - that log line is the point.
      expect {
        turn_engine.client.chat([{ role: 'user', content: 'hi' }])
      }.to raise_error(LLMError)

      log = File.read(turn_engine.locator.session_log_path)
      expect(log).to include('REQ: POST').and include('attempt 1/')
    end
  end

  # issue #276 / #280: a resumed run - startup OR mid-run /resume - is one
  # TurnEngine built under the settled id, so log, history and session dir all
  # carry that single identity and no rebind exists anywhere.
  describe 'startup resume via resume_data (issue #276)' do
    def seed_saved_session(id, yolo: true, output_palette: 'basic16', stream: true,
                           markdown: false, foreground_job: nil)
      FileUtils.mkdir_p(File.dirname(session_path(id, SessionLocator::SESSION_FILE)))
      data = {
        session_id:    id,
        created_at:    Time.now.iso8601,
        system_prompt: 'saved prompt',
        user_prompts:  2,
        messages:      [{ role: 'system', content: 'saved prompt' },
                        { role: 'user', content: 'earlier' },
                        { role: 'assistant', content: 'reply' }],
        yolo:          yolo,
        output_palette: output_palette,
        stream:        stream,
        markdown:      markdown,
        workdir:       workdir
      }
      # A session saved before issue #286 has no foreground key at all, which
      # the resume side reads as the default (job #0).
      data[:foreground_job] = foreground_job if foreground_job
      File.write(session_path(id, SessionLocator::SESSION_FILE), JSON.generate(data))
    end

    def saved_data(id)
      JSON.parse(File.read(session_path(id, SessionLocator::SESSION_FILE)),
                 symbolize_names: true)
    end

    it 'restores the conversation and the YOLO posture under the settled id' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id, yolo: true)

      turn_engine = build_turn_engine(session_id: id, resume_data: saved_data(id))

      expect(turn_engine.locator.session_id).to eq(id)
      expect(turn_engine.session.chain.map(&:content)).to include('earlier')
      # The posture the session was saved with wins over the config initial
      # posture (#221 rule), and it is applied DURING construction - not by a
      # later resume call that would then need a logger rebind.
      expect(turn_engine.settings.yolo?).to be(true)
      expect(turn_engine.logger).to be_a(Logger)
      expect(turn_engine.locator.session_log_path).to include(id)
      # Only the resumed session's directory exists (issues #123 / #135).
      expect(saved_session_ids).to eq([id])
    end

    # issue #28: the streaming posture the user chose for THIS session must
    # survive the round trip - a session they set to streamed must not come
    # back buffered (the same rule as the YOLO posture).
    it 'restores the streaming posture the session was saved with' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id, stream: true)

      turn_engine = build_turn_engine(session_id: id, resume_data: saved_data(id))

      expect(turn_engine.settings.stream?).to be(true)
      expect(turn_engine.settings.stream_mode_label).to eq('STREAM')
    end

    # THE regression (#464): a resumed run must follow the CURRENT rules, not the
    # prompt captured at save time. Edit harness.md AFTER the save.
    it 'rebuilds the system prompt on resume, not the saved one' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id)
      File.write(File.join(workdir, 'harness.md'), "rule added after the save\n")

      turn_engine = build_turn_engine(session_id: id, resume_data: saved_data(id))

      expect(turn_engine.session.system_prompt).to include('rule added after the save')
      expect(turn_engine.session.system_prompt).not_to include('saved prompt')
      expect(turn_engine.session.chain.first.content).to include('rule added after the save')
    end

    # A saved session naming a model this run's config no longer has is a stale
    # name, not a broken run: the run already resolved its own model from its own
    # config, and the resume keeps it. Raising here aborted the whole resume over
    # one stale key - and a layered resume (issue #548) asks once per saved job.
    it 'resumes on the run model when the saved model is no longer configured' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id)
      data = saved_data(id).merge(active_profile_id: 'gone-model')

      turn_engine = build_turn_engine(session_id: id, resume_data: data)

      expect(turn_engine.session_manager.active_profile_name).to eq('test-model')
      expect(turn_engine.model_config.active_profile_id).to eq('test-model')
      expect(turn_engine.session.pending?).to be(false)
    end

    # A run with a configured profile but no default_profile_id, resuming a
    # session whose saved id names no profile: it keeps its seeded model rather
    # than aborting the resume (aborting over a stale name was the owner's crash).
    it 'resumes on its seeded model when there is no default_profile_id and the saved id is unknown' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id)
      data = saved_data(id).merge(active_profile_id: 'gone-model')

      turn_engine = build_turn_engine(
        session_id: id,
        resume_data: data,
        model_profiles: [{ name: 'other-model', id: 'other-model' }])

      # No selection and no default: this run has no model to resume onto, so it
      # keeps the raw seed it was built with instead of aborting the resume.
      expect(turn_engine.model_config.active_profile_id).to be_nil
      expect(turn_engine.model_config.base_url).to be_nil
    end

    # A session saved BEFORE streaming existed has no key at all: that is not
    # an error, it is the buffered default.
    it 'treats a session with no streaming key as buffered' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id)
      data = saved_data(id)
      data.delete(:stream)

      turn_engine = build_turn_engine(session_id: id, resume_data: data)

      expect(turn_engine.settings.stream?).to be(false)
    end

    # issue #106: the markdown rendering posture travels with the session too
    # (a harness posture, like streaming). A session saved markdown-rendered
    # must not drop back to raw markdown on resume.
    it 'restores the markdown posture the session was saved with' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id, markdown: true)

      turn_engine = build_turn_engine(session_id: id, resume_data: saved_data(id))

      expect(turn_engine.settings.markdown?).to be(true)
    end

    # A session saved BEFORE markdown rendering existed has no key at all: that
    # is not an error, it is the markdown-off default.
    it 'treats a session with no markdown key as markdown off' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id)
      data = saved_data(id)
      data.delete(:markdown)

      turn_engine = build_turn_engine(session_id: id, resume_data: data)

      expect(turn_engine.settings.markdown?).to be(false)
    end

    # issue #303: the palette the session was saved with is restored during
    # construction, like the YOLO posture - a session the user set to 'none'
    # must not come back colored.
    it 'restores the output palette the session was saved with' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id, output_palette: 'none')

      turn_engine = build_turn_engine(session_id: id, resume_data: saved_data(id),
                              output_palette: 'default')

      expect(turn_engine.settings.output_palette.name).to eq('none')
    end

    it 'falls back to the default palette when the stored name no longer exists' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(id, output_palette: 'crayola')

      turn_engine = build_turn_engine(session_id: id, resume_data: saved_data(id))

      expect(turn_engine.settings.output_palette.name).to eq('default')
    end

    # issue #188: a run that changed postures but sent no prompt now saves a
    # session whose chain is JUST the system prompt. The resume side must
    # restore those postures (not choke on the empty conversation) so
    # --resume recovers them - the whole point of saving it.
    it 'restores the postures of a saved session that has no conversation yet' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      FileUtils.mkdir_p(File.dirname(session_path(id, SessionLocator::SESSION_FILE)))
      File.write(session_path(id, SessionLocator::SESSION_FILE), JSON.generate({
        session_id: id, created_at: Time.now.iso8601, system_prompt: 'saved prompt',
        messages: [{ role: 'system', content: 'saved prompt' }],
        yolo: true, stream: true, markdown: true, output_palette: 'basic16',
        workdir: workdir
      }))

      turn_engine = build_turn_engine(session_id: id, resume_data: saved_data(id))

      expect(turn_engine.settings.yolo?).to be(true)
      expect(turn_engine.settings.stream?).to be(true)
      expect(turn_engine.settings.markdown?).to be(true)
      expect(turn_engine.settings.output_palette.name).to eq('basic16')
      expect(turn_engine.session.chain.map(&:role)).to eq(['system'])
    end
  end

end

