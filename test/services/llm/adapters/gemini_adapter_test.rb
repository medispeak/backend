require "test_helper"
require "mocha/minitest"

# Gemini API (Interactions surface / Gemini Transcribe) adapter against stubbed
# HTTP (WebMock). Response shapes mirror the live API as probed 2026-12-11.
class GeminiAdapterTest < ActiveSupport::TestCase
  BASE_URL = "https://generativelanguage.googleapis.com".freeze
  URL = "#{BASE_URL}/v1beta/interactions".freeze
  WHISPER_TRANSLATE_URL = "https://api.openai.com/v1/audio/translations".freeze

  def config(model: "gemini-transcribe-1", options: {}, fallback: nil)
    Llm::Config.new(
      provider_kind: :gemini, provider_name: "Gemini", api_model_id: model,
      base_url: BASE_URL, api_key: "gm_test_key",
      capabilities: { accepts_audio: true, can_transcribe: true },
      options: options, fallback: fallback
    )
  end

  def whisper
    Llm::Config.new(
      provider_kind: :openai_compatible, provider_name: "OpenAI",
      api_model_id: "whisper-1", base_url: "https://api.openai.com/",
      api_key: "sk-test", capabilities: { can_transcribe: true }
    )
  end

  def adapter(cfg = config)
    Llm::Adapters::Gemini.new(cfg)
  end

  def audio(ext = ".webm", content = "opus-bytes")
    file = Tempfile.new([ "seg", ext ])
    file.binmode
    file.write(content)
    file.rewind
    file
  end

  def interaction(text: "The patient reports fever for 3 days.", language: "en", audio_tokens: 160,
                  output_tokens: 21, status: "completed")
    content = { type: "text", text: text }
    if language
      content[:annotations] = [
        { start_index: 0, end_index: text.bytesize, text: text, language_code: language, type: "word_info" }
      ]
    end
    {
      status: status,
      usage: {
        total_tokens: audio_tokens + 1 + output_tokens, total_input_tokens: audio_tokens + 1,
        input_tokens_by_modality: [ { modality: "text", tokens: 1 }, { modality: "audio", tokens: audio_tokens } ],
        total_output_tokens: output_tokens
      },
      steps: [ { type: "model_output", content: [ content ] } ],
      object: "interaction", model: "gemini-transcribe-1"
    }
  end

  def stub_ok(url: URL, **kwargs)
    stub_json(interaction(**kwargs), url: url)
  end

  def stub_json(body, url: URL)
    stub_request(:post, url).to_return(
      status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json
    )
  end

  def sent(req)
    JSON.parse(req.body)
  end

  test "posts inline base64 audio with the API key, model and store disabled" do
    stub_ok
    result = adapter.transcribe(audio, language: nil, mode: :transcribe, audio_seconds: 3)

    assert_equal "The patient reports fever for 3 days.", result.text
    assert_equal "en", result.language
    assert_equal "gemini-transcribe-1", result.model
    assert_equal "Gemini", result.provider
    assert_equal 3.0, result.usage.audio_seconds
    assert_equal 161, result.usage.input_tokens
    assert_equal 21, result.usage.output_tokens

    assert_requested(:post, URL) do |req|
      body = sent(req)
      req.headers["X-Goog-Api-Key"] == "gm_test_key" &&
        body["model"] == "gemini-transcribe-1" &&
        body["store"] == false &&
        body["input"] == [ { "type" => "audio", "data" => Base64.strict_encode64("opus-bytes"), "mime_type" => "audio/webm" } ] &&
        !body.key?("generation_config")
    end
  end

  test "a language hint is passed through as a BCP-47 language code" do
    stub_ok(language: nil)
    result = adapter.transcribe(audio, language: "ml-IN", mode: :transcribe)

    assert_nil result.language, "a hinted request reports no detected language; AsrStage falls back to the hint"
    assert_requested(:post, URL) do |req|
      sent(req).dig("generation_config", "transcription_config", "language_codes") == [ "ml-IN" ]
    end
  end

  test "the portable 'auto' hint keeps auto-detect (no transcription_config)" do
    stub_ok
    adapter.transcribe(audio, language: "auto", mode: :transcribe)

    assert_requested(:post, URL) { |req| !sent(req).key?("generation_config") }
  end

  test "options phrase_list becomes custom_vocabulary, blanks dropped and capped at Gemini's limit" do
    stub_ok
    terms = [ "Dolo 650", "", "Metformin" ] + (1..1200).map { |i| "term#{i}" }
    adapter(config(options: { phrase_list: terms })).transcribe(audio, language: "en", mode: :transcribe)

    assert_requested(:post, URL) do |req|
      vocab = sent(req).dig("generation_config", "transcription_config", "custom_vocabulary")
      vocab.first(2) == [ "Dolo 650", "Metformin" ] && vocab.size == Llm::Adapters::Gemini::MAX_VOCABULARY_TERMS
    end
  end

  test "duration is derived from audio tokens (25/s) when the caller has none" do
    stub_ok(audio_tokens: 1430)
    result = adapter.transcribe(audio, mode: :transcribe, audio_seconds: 0)

    assert_in_delta 57.2, result.usage.audio_seconds, 0.0001
    assert_not result.usage.estimated
  end

  test "a missing usage block bills the caller's duration and is flagged estimated" do
    body = interaction
    body.delete(:usage)
    stub_json(body)
    result = adapter.transcribe(audio, mode: :transcribe, audio_seconds: 4)

    assert_equal 4.0, result.usage.audio_seconds
    assert_equal 0, result.usage.total_tokens
    assert result.usage.estimated
  end

  test "translate is refused before any audio is sent" do
    error = assert_raises(Llm::BadResponse) { adapter.transcribe(audio, mode: :translate) }

    assert_match(/translate/, error.message)
    assert_not_requested(:post, URL)
  end

  test "a translate assignment falls back to Whisper with the full audio" do
    whisper_body = nil
    stub_request(:post, WHISPER_TRANSLATE_URL).with { |req| whisper_body = req.body; true }.to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { text: "The patient has a fever" }.to_json
    )

    result = Llm::Caller.transcribe(config(fallback: whisper), audio(".webm", "full-recording"),
                                    language: "ml", mode: :translate, audio_seconds: 3)

    assert_equal "The patient has a fever", result.text
    assert_equal "whisper-1", result.model
    assert_includes whisper_body, "full-recording"
    assert_not_requested(:post, URL)
  end

  test "each upload container maps to a mime_type Gemini accepts" do
    stub_ok
    {
      ".wav" => "audio/wav", ".mp3" => "audio/mp3", ".mp4" => "audio/m4a", ".m4a" => "audio/m4a",
      ".aac" => "audio/aac", ".ogg" => "audio/ogg", ".flac" => "audio/flac", ".opus" => "audio/opus"
    }.each do |ext, mime|
      adapter.transcribe(audio(ext), mode: :transcribe)
      assert_requested(:post, URL) { |req| sent(req)["input"].first["mime_type"] == mime }
      WebMock::RequestRegistry.instance.reset!
    end
  end

  test "an IO without a path is sent as the browser recorder's WebM" do
    stub_ok
    adapter.transcribe(StringIO.new("opus-bytes"), mode: :transcribe)

    assert_requested(:post, URL) { |req| sent(req)["input"].first["mime_type"] == "audio/webm" }
  end

  test "an unsupported container is refused before any request" do
    assert_raises(Llm::BadResponse) { adapter.transcribe(audio(".amr"), mode: :transcribe) }
    assert_not_requested(:post, URL)
  end

  test "an incomplete interaction is a billed BadResponse" do
    stub_ok(status: "incomplete")
    error = assert_raises(Llm::BadResponse) { adapter.transcribe(audio, mode: :transcribe) }

    assert_match(/status=incomplete/, error.message)
    assert error.billable?, "the provider counted those tokens"
    assert_equal 161, error.usage.input_tokens
  end

  test "silence is an empty transcript, not an error" do
    stub_json({ status: "completed", usage: { total_input_tokens: 25, total_output_tokens: 0 },
                steps: [ { type: "model_output", content: [] } ] })
    result = adapter.transcribe(audio, mode: :transcribe)

    assert_equal "", result.text
    assert_nil result.language
  end

  test "multiple text parts are joined and non-text steps ignored" do
    stub_json({
      status: "completed",
      steps: [
        { type: "thought", content: [ { type: "text", text: "thinking" } ] },
        { type: "model_output", content: [ { type: "text", text: "Line one." }, { type: "text", text: "Line two." } ] }
      ]
    })
    assert_equal "Line one.\nLine two.", adapter.transcribe(audio, mode: :transcribe).text
  end

  test "malformed annotations yield nil language, not a TypeError" do
    stub_json({
      status: "completed",
      steps: [ { type: "model_output", content: [ { type: "text", text: "ok", annotations: [ "junk", 1, nil ] }, 7 ] }, "x" ]
    })
    result = adapter.transcribe(audio, mode: :transcribe)

    assert_equal "ok", result.text
    assert_nil result.language
  end

  test "a non-JSON 200 maps to BadResponse so Caller falls back" do
    stub_request(:post, URL).to_return(
      status: 200, headers: { "Content-Type" => "text/html" }, body: "<html>gateway</html>"
    )
    assert_raises(Llm::BadResponse) { adapter.transcribe(audio, mode: :transcribe) }
  end

  test "a JSON 200 without steps maps to BadResponse" do
    stub_json({ status: "completed" })
    assert_raises(Llm::BadResponse) { adapter.transcribe(audio, mode: :transcribe) }
  end

  test "a 4xx maps to BadResponse carrying the provider's error detail" do
    stub_request(:post, URL).to_return(
      status: 400, headers: { "Content-Type" => "application/json" },
      body: { error: { code: 400, message: "API key not valid.", status: "INVALID_ARGUMENT" } }.to_json
    )
    error = assert_raises(Llm::BadResponse) { adapter.transcribe(audio, mode: :transcribe) }
    assert_match(/status 400/, error.message)
    assert_match(/API key not valid/, error.message)
  end

  test "a 429 maps to RateLimited" do
    stub_request(:post, URL).to_return(status: 429, body: "slow down")
    assert_raises(Llm::RateLimited) { adapter.transcribe(audio, mode: :transcribe) }
  end

  test "options gemini_api_version overrides the API version path segment" do
    url = "#{BASE_URL}/v1/interactions"
    stub_ok(url: url)
    adapter(config(options: { gemini_api_version: "v1" })).transcribe(audio, mode: :transcribe)

    assert_requested(:post, url)
  end

  test "the model id flows from config, so new Gemini speech models are a data change" do
    stub_ok
    result = adapter(config(model: "gemini-transcribe-2")).transcribe(audio, mode: :transcribe)

    assert_equal "gemini-transcribe-2", result.model
    assert_requested(:post, URL) { |req| sent(req)["model"] == "gemini-transcribe-2" }
  end

  test "structuring is refused as a BadResponse, not a NotImplementedError" do
    assert_raises(Llm::BadResponse) { adapter.structure(messages: [], schema: {}) }
  end

  test "the registry resolves the gemini provider kind" do
    assert_instance_of Llm::Adapters::Gemini, Llm::Registry.adapter_for(config)
  end

  test "Gemini Transcribe audio is priced per minute from its audio price row" do
    AudioModelPrice.create!(provider: "Gemini", model: "gemini-transcribe-1", price_per_minute: 0.0032,
                            currency: "USD", effective_at: 1.day.ago)
    stub_ok(audio_tokens: 1500)
    result = adapter.transcribe(audio, mode: :transcribe)

    cost = Metering::PriceBook.cost(function: :asr, provider: result.provider, model: result.model, usage: result.usage)
    assert_equal BigDecimal("0.0032"), cost[:cost]
  end
end
