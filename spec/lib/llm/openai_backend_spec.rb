# frozen_string_literal: true

require 'spec_helper'
require 'logger'
require 'model_config'
require 'llm/openai_backend'

RSpec.describe LLM::OpenAIBackend do
  let(:logger) { Logger.new(File::NULL) }
  let(:options) do
    {
      base_url: 'http://127.0.0.1:11434',
      active_profile_id: 'test-model',
      model: 'qwen2.5-coder:7b',
      api: 'openai'
    }
  end
  let(:backend) { described_class.new(ModelConfig.new(options), logger: logger) }

  # build_body / parse_response are the backend's contract; test them
  # directly (no network layer). The subclass methods are private - that is
  # intentional - so send(:) is used here.
  def body(messages, tools: nil, stream: false)
    backend.send(:build_body, messages, tools, stream: stream)
  end
  def parsed(json)               = backend.send(:parse_response, json)

  describe '#api_type' do
    it 'returns :openai' do
      expect(backend.api_type).to eq(LLM::OPENAI)
    end
  end

  describe 'request body (issue #197)' do
    it 'targets /chat/completions (appended to the configured base url)' do
      # The base url carries the /v1 prefix (Ollama's /v1-compatible server);
      # the backend appends ONLY /chat/completions - no URL rewriting.
      expect(backend.send(:endpoint_path)).to eq('/chat/completions')
    end

    it 'includes model and messages' do
      b = body([{ role: 'user', content: 'hi' }])
      expect(b[:model]).to eq('qwen2.5-coder:7b')
      expect(b[:messages]).to eq([{ role: 'user', content: 'hi' }])
    end

    it 'does NOT include a nested options block (OpenAI schema has no num_ctx)' do
      expect(body([{ role: 'user', content: 'hi' }])).not_to have_key(:options)
    end

    # issue #215: the config owns every sampling/generation value. A key
    # that is not set is NOT sent, so the server's own default applies -
    # there are no code-side defaults to leak into the request.
    it 'omits all sampling fields when none are configured' do
      b = body([{ role: 'user', content: 'hi' }])
      %i[temperature top_p top_k min_p presence_penalty repeat_penalty
         max_tokens reasoning_effort].each do |key|
        expect(b).not_to have_key(key), "expected #{key} to be omitted"
      end
    end

    it 'sends sampling fields only when configured' do
      options[:temperature] = 0.6
      options[:max_tokens]  = 4096
      b = body([{ role: 'user', content: 'hi' }])
      expect(b[:temperature]).to eq(0.6)
      expect(b[:max_tokens]).to eq(4096)
      expect(b).not_to have_key(:top_p)
    end

    it 'sends reasoning_effort at the top level when configured (issue #215: the OpenAI schema reads it there)' do
      options[:reasoning_effort] = 'high'
      b = body([{ role: 'user', content: 'hi' }])
      expect(b[:reasoning_effort]).to eq('high')
    end

    it 'omits reasoning_effort when not configured' do
      expect(body([{ role: 'user', content: 'hi' }])).not_to have_key(:reasoning_effort)
    end

    it 'honours profile overrides for sampling parameters' do
      options[:temperature] = 0.9
      options[:top_p]       = 0.5
      b = body([{ role: 'user', content: 'hi' }])
      expect(b[:temperature]).to eq(0.9)
      expect(b[:top_p]).to eq(0.5)
    end

  describe 'message serialization (issue #215)' do
    it 'keeps string tool-call arguments as-is (the OpenAI wire shape)' do
      m = [{ role: 'assistant', content: nil,
             tool_calls: [{ id: 'c1', function: { name: 'f', arguments: '{"a":1}' } }] }]
      expect(backend.send(:serialize_messages, m)).to eq(m)
    end

    # A reasoning model's own thinking is stored on the chain under :reasoning
    # and must come back on the wire under the field the endpoint reads
    # (reasoning_content), never under the chain's own key name.
    it 'echoes a stored reasoning back as reasoning_content' do
      out = backend.send(:serialize_messages,
        [{ role: 'assistant', content: 'c', reasoning: 'thinking...' }]).first
      expect(out[:reasoning_content]).to eq('thinking...')
      expect(out).not_to have_key(:reasoning)
    end

    # A non-reasoning model's turn has no :reasoning, so nothing is added and
    # its wire message stays exactly the OpenAI schema.
    it 'adds no reasoning_content when the message carries no reasoning' do
      m = { role: 'assistant', content: 'c', tool_calls: [] }
      expect(backend.send(:serialize_messages, [m]).first).to eq(m)
    end
  end

  # issue #449: a tool result that carried images rides to an OpenAI-compatible
  # endpoint as a content ARRAY (text part + one image_url data URI per image),
  # and only for a profile that declared 'vision:'. The canonical images: key is
  # the harness chain shape - it must never appear in the body unconverted.
  describe 'image payloads (issue #449)' do
    def tool_msg
      { role: 'tool', tool_call_id: 'c1', content: 'shot',
        images: [{ mime_type: 'image/png', base64: 'aGk=' }] }
    end

    def serialized(msg)
      backend.send(:serialize_messages, [msg]).first
    end

    it 'converts the content into a text + image_url part array' do
      options[:vision] = true

      expect(serialized(tool_msg)[:content]).to eq([
        { type: 'text', text: 'shot' },
        { type: 'image_url', image_url: { url: 'data:image/png;base64,aGk=' } }
      ])
    end

    it 'drops the canonical images: key from the wire message' do
      options[:vision] = true

      expect(serialized(tool_msg)).not_to have_key(:images)
    end

    it 'strips images: even for a profile that did not declare vision' do
      out = serialized(tool_msg)

      expect(out).not_to have_key(:images)
      expect(out[:content]).to eq('shot')
    end

    it 'leaves a message without images as-is' do
      options[:vision] = true
      m = { role: 'user', content: 'hi' }

      expect(serialized(m)).to eq(m)
    end
  end

    it 'includes tools when provided' do
      tools = [{ type: 'function', function: { name: 't', parameters: {} } }]
      expect(body([{}], tools: tools)[:tools]).to eq(tools)
    end

    it 'omits tools when none provided' do
      expect(body([{}])).not_to have_key(:tools)
    end

    # issue #28: the CALLER's per-request decision reaches this endpoint's
    # wire shape. The OpenAI schema reads the flag at top level, and usage is
    # only reported on a streamed response when asked for explicitly - without
    # stream_options the harness would lose its token accounting for every
    # streamed turn.
    it 'sends stream: true with include_usage when the request asks for a stream' do
      b = body([{ role: 'user', content: 'hi' }], stream: true)

      expect(b[:stream]).to be(true)
      expect(b[:stream_options]).to eq(include_usage: true)
    end

    # The default (no stream asked for) sends NOTHING stream-related: the
    # buffered request is byte-identical to what it was before streaming
    # existed.
    it 'sends no stream keys when the request does not ask for a stream' do
      b = body([{ role: 'user', content: 'hi' }])

      expect(b).not_to have_key(:stream)
      expect(b).not_to have_key(:stream_options)
    end

    it 'keeps sampling fields alongside a stream request' do
      options[:temperature] = 0.4
      b = body([{}], stream: true)

      expect(b[:temperature]).to eq(0.4)
      expect(b[:stream]).to be(true)
    end
  end

  describe 'response normalization' do
    it 'maps the OpenAI choices[0].message into the normalized shape' do
      result = parsed({
        choices: [{ message: { role: 'assistant', content: 'hello' } }],
        usage:   { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 }
      })
      msg = result[:choices].first[:message]
      expect(msg[:role]).to eq('assistant')
      expect(msg[:content]).to eq('hello')
      expect(msg[:reasoning]).to be_nil
      expect(msg[:tool_calls]).to be_nil
      usage = { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 }
      expect(result[:usage]).to eq(usage)
    end

    it 'maps reasoning_content to reasoning' do
      msg    = { role: 'assistant', content: 'c', reasoning_content: 'r' }
      result = parsed({ choices: [{ message: msg }] })
      expect(result[:choices].first[:message][:reasoning]).to eq('r')
    end

    it 'keeps string tool-call arguments as-is' do
      result = parsed({
        choices: [{
          message: {
            role: 'assistant', content: nil,
            tool_calls: [
              { id: 'x', function: { name: 'f', arguments: '{"a":1}' } }
            ]
          }
        }]
      })
      tc = result[:choices].first[:message][:tool_calls].first
      expect(tc[:id]).to eq('x')
      expect(tc[:function][:arguments]).to eq('{"a":1}')
    end

    # issue #345: finish_reason reaches the harness, where a truncation is an
    # event (doc/truncation_design.md). Present ONLY when the server sent one.
    it 'carries choices[0].finish_reason at the top level' do
      result = parsed({
        choices: [{ message: { role: 'assistant', content: 'c' }, finish_reason: 'length' }]
      })

      expect(result[:finish_reason]).to eq('length')
    end

    it 'omits finish_reason when the response reports none' do
      result = parsed({ choices: [{ message: { role: 'assistant', content: 'c' } }] })

      expect(result).not_to have_key(:finish_reason)
    end

    it 'omits usage when the response has none' do
      result = parsed({ choices: [{ message: { role: 'assistant', content: 'c' } }] })
      expect(result).not_to have_key(:usage)
    end

    # issue #251: the extended performance fields ride through, and ONLY when
    # the response sent them (the core keys stay the contract call_llm relies
    # on; llama.cpp and Ollama's /v1 shim add these to this wire shape).
    it 'carries the cache depth and timings beside the core counts' do
      result = parsed({
        choices: [{ message: { role: 'assistant', content: 'c' } }],
        usage:   { prompt_tokens: 1000, completion_tokens: 50, total_tokens: 1050,
                   prompt_tokens_details: { cached_tokens: 768 } },
        timings: { prompt_ms: 410.5, predicted_ms: 1310.2, predicted_per_second: 38.2 }
      })

      expect(result[:usage]).to include(
        prompt_tokens: 1000, completion_tokens: 50, total_tokens: 1050,
        cached_tokens: 768, prompt_eval_ms: 410.5, eval_ms: 1310.2,
        completion_tokens_per_second: 38.2
      )
    end

    it 'keeps a plain usage block at exactly the core keys' do
      result = parsed({
        choices: [{ message: { role: 'assistant', content: 'c' } }],
        usage:   { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 }
      })

      expect(result[:usage]).to eq(prompt_tokens: 10, completion_tokens: 5, total_tokens: 15)
    end

    it 'adds nothing when the only detail is a cache miss' do
      result = parsed({
        choices: [{ message: { role: 'assistant', content: 'c' } }],
        usage:   { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15,
                   prompt_tokens_details: { cached_tokens: 0 } }
      })

      expect(result[:usage]).to eq(prompt_tokens: 10, completion_tokens: 5, total_tokens: 15)
    end
  end

  describe 'base_url normalization' do
    it 'uses the configured url as-is (no rewriting; issue #215 follow-up)' do
      options[:base_url] = 'http://localhost:11434/v1'
      expect(backend.send(:base_url)).to eq('http://localhost:11434/v1')
    end

    it 'leaves a root url as-is too' do
      options[:base_url] = 'http://localhost:11434'
      expect(backend.send(:base_url)).to eq('http://localhost:11434')
    end

    it 'composes base url + endpoint path into the request url (no /v1 in between)' do
      options[:base_url] = 'http://localhost:11434/v1'
      expect(URI("#{backend.send(:base_url)}#{backend.send(:endpoint_path)}").to_s)
        .to eq('http://localhost:11434/v1/chat/completions')
    end
  end
end
