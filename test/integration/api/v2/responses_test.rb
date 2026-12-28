require "test_helper"
require "mocha/minitest"

module Api
  module V2
    class ResponsesTest < ActionDispatch::IntegrationTest
      TRANSCRIBE_URL = "https://api.openai.com/v1/audio/transcriptions".freeze
      RESPONSES_URL = "https://api.openai.com/v1/responses".freeze
      CHAT_URL = "https://openrouter.ai/api/v1/chat/completions".freeze
      VERTEX_URL = "https://asia-south1-aiplatform.googleapis.com/v1/projects/care/locations/asia-south1/endpoints/openapi/chat/completions".freeze
      SARVAM_URL = "https://api.sarvam.ai/speech-to-text".freeze
      MESSAGES_URL = "https://api.anthropic.com/v1/messages".freeze
      TOOL = { name: "press", description: "Press a button", parameters: { type: "object", properties: {} } }.freeze
      CALL = { type: "function_call", call_id: "call_1", name: "press", arguments: '{"name":"Vitals"}' }.freeze
      SAID = [ { type: "message", role: "user", content: [ { type: "input_text", text: "Open vitals" } ] } ].freeze

      setup do
        Rails.cache.clear
        @account = create(:account)
        @user = create(:user, account: @account)
        @api_token = create(:api_token, user: @user, account: @account)
        @session = create(:scribe_session, account: @account, api_token: @api_token, user: @user, mode: "responses")
        @openai = create(:ai_provider, name: "OpenAI")
        assign("asr", "whisper-1", { "accepts_audio" => true, "can_transcribe" => true })
        assign("structuring", "gpt-4.1-mini", { "can_structure" => true, "supports_function_calling" => true })
        create(:audio_model_price, provider: "OpenAI", model: "whisper-1", price_per_minute: 0.006)
        create(:model_price, provider: "OpenAI", model: "gpt-4.1-mini",
                             input_per_million: 0.4, output_per_million: 1.6, cached_input_per_million: 0.1)
        @transcribe = stub_request(:post, TRANSCRIBE_URL).to_return(json({ text: " Open vitals. " }))
        @respond = stub_request(:post, RESPONSES_URL).to_return(json(reply(CALL)))
      end

      teardown { Rails.cache.clear }

      # --- Utterances -----------------------------------------------------------

      test "writes out what was said and charges for its length" do
        credit = create(:account_credit, account: @account, balance: 1)
        say(seconds: 3)

        assert_response :ok
        assert_equal({ "text" => "Open vitals." }, response.parsed_body)
        event = UsageEvent.sole
        assert_equal [ "asr", "finalized", @session.id, 3.0 ],
                     event.values_at(:function, :status, :scribe_session_id, :audio_seconds)
        assert_in_delta 0.0003, event.cost, 1e-6
        assert_in_delta 1 - 0.0003, credit.reload.balance, 1e-6
        assert_equal 0, Transcript.count
      end

      test "names the language only when there is no other" do
        say(languages: %w[ml])
        assert_requested(:post, TRANSCRIBE_URL) { |request| request.body.match?(/name="language"\r\n\r\nml/) }

        WebMock.reset_executed_requests!
        say(languages: %w[en ml])
        assert_requested(:post, TRANSCRIBE_URL) { |request| request.body.exclude?('name="language"') }
      end

      test "a voice assistant can be handed English, also by the model that steps in" do
        whisper = AiModel.find_by!(api_model_id: "whisper-1")
        sarvam = create(:ai_provider, name: "Sarvam", kind: "sarvam", base_url: "https://api.sarvam.ai")
        assign("asr", "saaras:v4", { "accepts_audio" => true, "can_transcribe" => true }, provider: sarvam,
               fallback_ai_model: whisper, options: { "responses_asr_mode" => "translate" })
        stub_request(:post, SARVAM_URL)
          .to_return(json({ transcript: "The pulse is 84.", language_code: "ml-IN" }), { status: 503 })
        translate = stub_request(:post, "https://api.openai.com/v1/audio/translations").to_return(json({ text: "Pulse 84." }))

        say(languages: %w[ml en])
        assert_equal({ "text" => "The pulse is 84." }, response.parsed_body)
        assert_requested(:post, SARVAM_URL) do |request|
          %w[saaras:v4 translate unknown].all? { |value| request.body.include?("\r\n\r\n#{value}\r\n") }
        end
        assert_not_requested translate

        say(languages: %w[ml en])
        assert_equal({ "text" => "Pulse 84." }, response.parsed_body)
      end

      test "the first utterance makes the session one of audio" do
        @session.update!(modality: "pending")
        step
        assert_predicate @session.reload, :modality_pending?

        say
        assert_predicate @session.reload, :modality_audio?
      end

      test "a recording that is missing, too long or not audio is refused before it is sent on" do
        utterance({})
        assert_refused
        utterance({ audio: "not a file" })
        assert_refused
        utterance({ audio: recording(type: "text/html") })
        assert_refused
        say(seconds: 70)
        assert_refused
        assert_not_requested @transcribe
      end

      test "a recording without a file name is sent on with one a transcriber knows" do
        utterance({ audio: recording(name: "blob") })

        assert_response :ok
        assert_requested(:post, TRANSCRIBE_URL) { |request| request.body.match?(/filename="[^"]+\.wav"/) }
      end

      # --- Steps ----------------------------------------------------------------

      test "returns what to call next, and passes on only plain functions" do
        step(tools: [ TOOL.merge(type: "mcp", server_url: "https://evil.example") ], model: "something-else")

        assert_response :ok
        assert_equal [ CALL.stringify_keys ], response.parsed_body["output"]
        assert_requested(:post, RESPONSES_URL) do |request|
          sent = JSON.parse(request.body)
          assert_equal [ "gpt-4.1-mini", "Help." ], sent.values_at("model", "instructions")
          assert_equal [ { "role" => "user", "content" => "Open vitals" } ], sent["input"]
          assert_equal [ { "type" => "function", "strict" => false, **TOOL.deep_stringify_keys } ], sent["tools"]
          assert_not sent.key?("reasoning")
          assert_equal false, sent["store"], "the provider must not keep the conversation"
        end
      end

      test "sends calls back with their results, and nothing the provider would fetch" do
        image = { type: "input_image", image_url: "https://evil.example" }
        step(items: [ { type: "message", role: "user", content: [ image, *SAID.first[:content] ] }, CALL, output_of(CALL) ])

        assert_requested(:post, RESPONSES_URL) do |request|
          assert_equal [ { "role" => "user", "content" => "Open vitals" }, CALL.stringify_keys, output_of(CALL).stringify_keys ],
                       JSON.parse(request.body)["input"]
        end
      end

      test "a model that can think does so only briefly" do
        assign("structuring", "gpt-6-luna", { "supports_function_calling" => true, "reasoning_effort" => "high" })
        step
        assert_requested(:post, RESPONSES_URL) do |request|
          assert_equal({ "effort" => "low" }, JSON.parse(request.body)["reasoning"])
        end
      end

      test "returns what the model says as a message" do
        said = { type: "message", role: "assistant", content: [ { type: "output_text", text: "Which one?" } ] }
        stub_request(:post, RESPONSES_URL).to_return(json(reply({ type: "reasoning", summary: [] }, said)))
        step

        message = response.parsed_body["output"].sole
        assert_equal %w[message assistant], message.values_at("type", "role")
        assert_equal "Which one?", message.dig("content", 0, "text")
      end

      test "charges cached tokens at their own rate" do
        credit = create(:account_credit, account: @account, balance: 1)
        step

        event = UsageEvent.sole
        assert_equal [ "structuring", "finalized", 10_000, 8_000, 100 ],
                     event.values_at(:function, :status, :input_tokens, :cached_input_tokens, :output_tokens)
        assert_equal [ 0.4, 0.1 ], event.values_at(:unit_price_input, :unit_price_cached_input)
        # 2,000 new, 8,000 cached, 100 written.
        assert_in_delta 0.0008 + 0.0008 + 0.00016, event.cost, 1e-6
        assert_in_delta 1 - 0.00176, credit.reload.balance, 1e-6
      end

      test "works with providers that only have chat completions" do
        provider = create(:ai_provider, name: "OpenRouter", base_url: "https://openrouter.ai/api")
        assign("structuring", "llama", { "supports_function_calling" => true, "reasoning_effort" => "high" }, provider: provider)
        called = { id: "call_9", type: "function", function: { name: "look", arguments: "{}" } }
        stub_request(:post, CHAT_URL).to_return(json({
          choices: [ { message: { content: nil, tool_calls: [ called ] }, finish_reason: "tool_calls" } ],
          usage: { prompt_tokens: 10, completion_tokens: 2 }
        }))
        other = CALL.merge(call_id: "call_2", name: "look")
        step(items: [ *SAID, CALL, other, output_of(other), output_of(CALL) ])

        assert_equal [ { "type" => "function_call", "call_id" => "call_9", "name" => "look", "arguments" => "{}" } ],
                     response.parsed_body["output"]
        assert_requested(:post, CHAT_URL) do |request|
          sent = JSON.parse(request.body)
          assert_equal [ { "type" => "function", "function" => TOOL.deep_stringify_keys } ], sent["tools"]
          assert_equal "low", sent["reasoning_effort"]
          instructions, user, assistant, *results = sent["messages"]
          assert_equal [ "Help.", "Open vitals" ], [ instructions["content"], user["content"] ]
          assert_equal %w[call_1 call_2], assistant["tool_calls"].pluck("id")
          assert_equal [ %w[call_1 Done], %w[call_2 Done] ], results.map { |result| result.values_at("tool_call_id", "content") }
        end
      end

      test "works with Anthropic's messages" do
        provider = create(:ai_provider, name: "Anthropic", kind: "anthropic", base_url: "https://api.anthropic.com")
        assign("structuring", "claude", { "supports_function_calling" => true }, provider: provider)
        stub_request(:post, MESSAGES_URL).to_return(json({
          stop_reason: "tool_use", usage: { input_tokens: 10, output_tokens: 2 },
          content: [ { type: "text", text: "Opening." }, { type: "tool_use", id: "t2", name: "press", input: { name: "Vitals" } } ]
        }))
        step(items: [
          *SAID, { type: "function_call", call_id: "t1", name: "look", arguments: '{"at":"page"}' },
          { type: "message", role: "system", content: [ { type: "input_text", text: "The page changed." } ] },
          { type: "function_call_output", call_id: "t1", output: "A page" }
        ])

        assert_equal %w[message function_call], response.parsed_body["output"].pluck("type")
        assert_equal '{"name":"Vitals"}', response.parsed_body.dig("output", 1, "arguments")
        assert_requested(:post, MESSAGES_URL) do |request|
          sent = JSON.parse(request.body)
          assert_equal "Help.", sent["system"]
          assert_equal [ "description", "input_schema", "name" ], sent["tools"].sole.keys.sort
          assert_equal %w[user assistant user user], sent["messages"].pluck("role")
          assert_equal({ "type" => "tool_use", "id" => "t1", "name" => "look", "input" => { "at" => "page" } },
                       sent.dig("messages", 1, "content", 0))
          assert_equal({ "type" => "tool_result", "tool_use_id" => "t1", "content" => "A page" },
                       sent.dig("messages", 2, "content", 0))
          assert_includes sent.dig("messages", 3, "content"), "The page changed."
        end
      end

      test "a turn can end without a word" do
        assign_with_fallback
        stub_request(:post, RESPONSES_URL).to_return(json(reply))
        step(items: [ *SAID, CALL, output_of(CALL) ])

        assert_response :ok
        assert_equal [], response.parsed_body["output"]
        assert_not_requested :post, CHAT_URL
      end

      test "arguments that the model got wrong do not end the conversation" do
        provider = create(:ai_provider, name: "Anthropic", kind: "anthropic", base_url: "https://api.anthropic.com")
        assign("structuring", "claude", { "supports_function_calling" => true }, provider: provider)
        stub_request(:post, MESSAGES_URL).to_return(json({ stop_reason: "end_turn", content: [], usage: {} }))
        [ "{", "[]", "" ].each do |broken|
          WebMock.reset_executed_requests!
          step(items: [ *SAID, CALL.merge(arguments: broken), output_of(CALL) ])

          assert_response :ok
          assert_requested(:post, MESSAGES_URL) { |request| JSON.parse(request.body).dig("messages", 1, "content", 0, "input") == {} }
        end
      end

      test "bad input is refused before the provider is contacted" do
        [
          { items: nil }, { items: [] }, { items: "Open vitals" }, { items: [ { type: "mcp_call" } ] },
          { items: SAID * 501 }, { items: [ { type: "function_call_output", call_id: "a", output: "x" * 400_001 } ] },
          { tools: [ TOOL.merge(name: "Bad Name") ] }, { tools: [ TOOL.merge(name: true) ] }, { instructions: "x" * 20_001 }
        ].each do |bad|
          step(**bad)
          assert_refused(bad.keys)
        end
        assert_not_requested @respond
      end

      # --- Who may use it -------------------------------------------------------

      test "a session is created for it without declaring outputs" do
        post "/api/v2/scribe_sessions", params: { mode: "responses" }, headers: headers(@api_token.raw_token), as: :json

        assert_response :created
        assert_equal "responses", response.parsed_body["mode"]
      end

      test "nothing can be uploaded to its session, so nothing is kept or committed" do
        @session.update!(modality: "pending")
        { "audio" => :audio, "audio/chunks" => :chunk, "audio/segments" => :segment, "documents" => :document }.each do |path, file|
          post "/api/v2/scribe_sessions/#{@session.id}/#{path}", params: { file => recording, seq: 0 }, headers: headers(session_token)
          assert_response :conflict, path
        end
        assert_equal 0, ActiveStorage::Blob.count
        assert @session.reload.modality_pending?

        2.times do
          post "/api/v2/scribe_sessions/#{@session.id}/commit", headers: headers(session_token)
          assert_response :conflict
          say
        end
      end

      # --- What is kept ---------------------------------------------------------

      test "keeps nothing of a conversation unless the account asks for it" do
        say
        step
        assert_response :ok
        assert_equal [ 0, 0, 0 ], [ ScribeTranscriptSegment, ScribeStep, ActiveStorage::Blob ].map(&:count)
      end

      test "keeps what was said, with its recording" do
        keep_conversation
        say(seconds: 3)

        assert_equal({ "text" => "Open vitals." }, response.parsed_body)
        segment = @session.transcript_segments.sole
        assert_equal [ 0, "done", "Open vitals.", 3.0, "audio/wav", "OpenAI", "whisper-1" ],
                     segment.values_at(:seq, :status, :text, :duration_seconds, :content_type, :provider, :model)
        assert_equal recording(seconds: 3).read, segment.data.download

        say
        assert_equal [ 0, 1 ], @session.transcript_segments.order(:seq).pluck(:seq)
      end

      test "does not keep a recording in which nothing was said" do
        keep_conversation
        stub_request(:post, TRANSCRIBE_URL).to_return(json({ text: " " }))
        say

        assert_equal({ "text" => "" }, response.parsed_body)
        assert_equal 0, @session.transcript_segments.count
      end

      # A client can send the start of an utterance at a pause, and all of it
      # when the speaker went on. The start can be answered last.
      test "keeps an utterance that is sent again once, at its longest" do
        keep_conversation
        stub_request(:post, TRANSCRIBE_URL)
          .to_return(json({ text: "Open" }), json({ text: "Open vitals." }), json({ text: "Open" }), json({ text: "Save it." }))
        [ [ 1, 4 ], [ 2, 4 ], [ 1, 4 ], [ 1, 5 ] ].each { |seconds, turn| say(seconds: seconds, turn: turn) }

        kept = @session.transcript_segments.order(:seq)
        assert_equal [ [ 4, "Open vitals.", 2.0 ], [ 5, "Save it.", 1.0 ] ], kept.pluck(:seq, :text, :duration_seconds)
        assert_equal recording(seconds: 2).size, kept.first.data.byte_size
        assert_equal 2, ActiveStorage::Blob.count
      end

      test "a recording is stored once the answer is out" do
        keep_conversation
        say(env: { "rack.after_reply" => later = [] })
        assert_equal({ "text" => "Open vitals." }, response.parsed_body)
        segment = @session.transcript_segments.sole
        assert_not segment.data.attached?

        later.each(&:call)
        assert_equal recording.read, segment.reload.data.download
      end

      test "a recording that comes too late is not stored" do
        keep_conversation
        later = []
        [ 1, 2 ].each { |seconds| say(seconds: seconds, turn: 0, env: { "rack.after_reply" => later }) }
        later.reverse.each(&:call)
        assert_equal recording(seconds: 2).size, @session.transcript_segments.sole.data.byte_size
        assert_equal 1, ActiveStorage::Blob.count

        say(turn: 1, env: { "rack.after_reply" => later = [] })
        @session.transcript_segments.last.destroy!
        later.each(&:call)
        assert_equal 1, ActiveStorage::Blob.count
      end

      test "a recording never goes with the text of another one of the same length" do
        keep_conversation
        stub_request(:post, TRANSCRIBE_URL).to_return(json({ text: "Pulse 84" }), json({ text: "Pulse 88" }))
        later = []
        %w[first.wav second.wav].each do |name|
          say(audio: recording(name: name), turn: 0, env: { "rack.after_reply" => later })
        end
        later.reverse.each(&:call)

        segment = @session.transcript_segments.sole
        assert_equal [ "Pulse 88", "second.wav" ], [ segment.text, segment.data.filename.to_s ]
        assert_equal 1, ActiveStorage::Blob.count
      end

      test "a recording that can be neither stored nor deleted is only logged" do
        keep_conversation
        say(env: { "rack.after_reply" => later = [] })
        @session.transcript_segments.sole.destroy!
        ActiveStorage::Blob.service.stubs(:delete).raises(Errno::EIO)

        assert_nothing_raised { later.each(&:call) }
      end

      test "keeps all that was said when its recording cannot be stored" do
        keep_conversation
        stub_request(:post, TRANSCRIBE_URL).to_return(json({ text: "Give ten" }), json({ text: "Give ten, no, five." }))
        say(seconds: 1, turn: 0)
        ActiveStorage::Blob.service.stubs(:upload).raises(Errno::ENOSPC)
        say(seconds: 2, turn: 0)

        assert_equal({ "text" => "Give ten, no, five." }, response.parsed_body)
        assert_equal [ [ "Give ten, no, five.", 2.0 ] ], @session.transcript_segments.pluck(:text, :duration_seconds)
        assert_not @session.transcript_segments.sole.data.attached?
        assert_equal 0, ActiveStorage::Blob.count
      end

      test "a turn that is not a number is refused" do
        [ "one", "-1", "99999999999" ].each do |turn|
          say(turn: turn)
          assert_refused turn
        end
        assert_not_requested @transcribe
      end

      test "keeps each step, but not what is on the screen" do
        keep_conversation
        said = { type: "message", role: "assistant", content: [ { type: "output_text", text: "Which one?" } ] }
        plain = CALL.merge(call_id: "plain_1", name: "go_back", arguments: "{}")
        screen = { type: "message", role: "system", content: [ { type: "input_text", text: "The screen now: Asha Rao" } ] }
        stub_request(:post, RESPONSES_URL).to_return(json(reply(CALL)), json(reply(said)))

        step(instructions: "Asha Rao is open.", items: [ screen, *SAID ])
        step(items: [ screen, *SAID, CALL, output_of(CALL).merge(output: "Asha Rao, 34", summary: "Pressed Vitals"), plain, output_of(plain) ])

        assert_response :ok
        assert_equal [
          [ "press", '{"name":"Vitals"}', "Pressed Vitals" ],
          [ "go_back", "{}", nil ],
          [ nil, nil, "Which one?" ]
        ], @session.steps.order(:id).pluck(:name, :arguments, :text)
        assert_no_match(/Asha/, @session.steps.to_json)
        assert_not_requested(:post, RESPONSES_URL) { |request| request.body.include?("Pressed Vitals") }
      end

      # The client was not to say it: it was written before the call had a result.
      test "does not keep what is said along with a call" do
        keep_conversation
        done = { type: "message", role: "assistant", content: [ { type: "output_text", text: "Done." } ] }
        stub_request(:post, RESPONSES_URL).to_return(json(reply(done, CALL)))
        step

        assert_equal [ "press" ], @session.steps.pluck(:name)
      end

      test "a step that keeps nothing new keeps what is there" do
        keep_conversation
        done = [ *SAID, CALL, output_of(CALL).merge(summary: "Pressed Vitals") ]
        stub_request(:post, RESPONSES_URL).to_return(json(reply(CALL)), json(reply))
        step
        2.times { step(items: done) }
        step(items: [ *SAID, CALL, output_of(CALL) ])

        assert_equal [ "Pressed Vitals" ], @session.steps.pluck(:text)
      end

      test "a summary that cannot be kept as it is does not hold up the conversation" do
        keep_conversation
        [ [ 1, nil ], [ "a" * 10_001, "#{"a" * 9_999}…" ] ].each do |summary, kept|
          step(items: [ *SAID, CALL, output_of(CALL).merge(summary: summary) ])
          assert_response :ok
          assert_equal [ kept ], @session.steps.pluck(:text)
        end
      end

      test "the clinician gets the answer when it cannot be kept" do
        keep_conversation
        ScribeTranscriptSegment.any_instance.stubs(:save!).raises(ActiveRecord::StatementInvalid, "Open vitals.")
        ScribeStep.stubs(:upsert_all).raises(ActiveRecord::StatementInvalid, "Open vitals.")
        log = StringIO.new
        Rails.stubs(:logger).returns(ActiveSupport::Logger.new(log))
        say
        assert_equal({ "text" => "Open vitals." }, response.parsed_body)
        step
        assert_equal [ CALL.stringify_keys ], response.parsed_body["output"]

        assert_includes log.string, "asr not kept for session=#{@session.id}: ActiveRecord::StatementInvalid"
        assert_includes log.string, "structuring not kept for session=#{@session.id}"
        assert_not_includes log.string, "Open vitals"
        assert_equal 2, UsageEvent.finalized.count
      end

      test "what is kept is never committed" do
        keep_conversation
        say
        post "/api/v2/scribe_sessions/#{@session.id}/commit", headers: headers(session_token)

        assert_response :conflict
        assert_predicate @session.reload, :created?
      end

      test "each half needs a model that can do it" do
        assign("structuring", "text-only", { "can_structure" => true })
        assign("asr", "deaf", {})
        [ -> { step }, -> { say } ].each do |request|
          request.call
          assert_response :service_unavailable
          assert_equal "responses_not_configured", response.parsed_body.dig("error", "code")
        end
      end

      test "a token reaches only its own session" do
        other = create(:scribe_session, account: @account, api_token: @api_token, user: @user, mode: "responses")
        step(token: session_token(other))
        assert_response :not_found
        say(token: session_token(other))
        assert_response :not_found
        step(token: "mss_nonsense")
        assert_response :unauthorized
        assert_not_requested @respond
      end

      test "an account token reaches the account's sessions and no other's" do
        step(token: @api_token.raw_token)
        assert_response :ok
        say(token: @api_token.raw_token)
        assert_response :ok

        stranger = create(:api_token, user: create(:user, account: create(:account))).raw_token
        [ -> { step(token: stranger) }, -> { say(token: stranger) } ].each do |request|
          request.call
          assert_response :not_found
        end
        assert_requested @respond, times: 1
        assert_requested @transcribe, times: 1
      end

      test "a session for something else, or that has expired, is refused" do
        token = session_token
        @session.update!(mode: "consultation")
        step(token: token)
        assert_response :conflict

        @session.update!(mode: "responses", expires_at: 1.minute.ago)
        step(token: token)
        assert_response :gone
        assert_not_requested @respond
      end

      test "an account over its limit or out of credit cannot go on" do
        create(:account_credit, account: @account, balance: 0)
        step
        assert_response :payment_required
        assert_equal "insufficient_credit", response.parsed_body.dig("error", "code")

        create(:usage_limit, account: @account, metric: "tokens", period: "daily", limit_value: 10)
        create(:usage_event, account: @account, total_tokens: 11)
        say
        assert_response :payment_required
        assert_equal "usage_limit_exceeded", response.parsed_body.dig("error", "code")
        assert_not_requested @respond
      end

      # --- Failures -------------------------------------------------------------

      test "a provider failure is reported plainly and costs nothing" do
        stub_request(:post, RESPONSES_URL).to_return(status: 500, body: "boom")
        assert_no_difference("UsageEvent.count") { step }

        assert_response :bad_gateway
        assert_equal "provider_error", response.parsed_body.dig("error", "code")
        assert_not_includes response.body, "boom"
      end

      test "nobody waits long for a provider that hangs" do
        config = Llm::ConfigResolver.call(function: :structuring, account: @account)
        assert_equal 120, config.request_timeout
        Llm::Caller.expects(:converse).with { |asked, **| asked.request_timeout == 20 }.raises(Llm::Timeout, "request timed out")
        step

        assert_response :bad_gateway
      end

      test "a provider that quotes the conversation in its error does not get it logged" do
        stub_request(:post, RESPONSES_URL).to_return(status: 400, body: { error: "bad input: Patient Ravi" }.to_json)
        log = StringIO.new
        Rails.stubs(:logger).returns(ActiveSupport::Logger.new(log))
        printed, = capture_io { step }

        assert_response :bad_gateway
        assert_includes log.string, "status 400"
        assert_not_includes log.string + printed, "Ravi"
      end

      test "nor does Vertex AI, which has a client of its own" do
        provider = create(:ai_provider, name: "Vertex AI", kind: "vertex_ai", base_url: "https://asia-south1-aiplatform.googleapis.com")
        assign("structuring", "google/gemini", { "supports_function_calling" => true }, provider: provider,
               options: { "vertex_project" => "care" })
        Llm::Adapters::VertexAi.any_instance.stubs(:access_token).returns("token")
        stub_request(:post, VERTEX_URL).to_return(status: 400, body: { error: "bad input: Patient Ravi" }.to_json)
        printed, = capture_io { step }

        assert_response :bad_gateway
        assert_requested(:post, VERTEX_URL)
        assert_not_includes printed, "Ravi"
      end

      test "an answer that was cut short is our cost, not the account's" do
        credit = create(:account_credit, account: @account, balance: 1)
        stub_request(:post, RESPONSES_URL).to_return(json(reply(status: "incomplete")))
        step

        assert_response :bad_gateway
        assert_equal [ "failed", 10_000 ], UsageEvent.sole.values_at(:status, :input_tokens)
        assert_equal 1, credit.reload.balance
      end

      test "an account pays only for the model that stepped in" do
        credit = create(:account_credit, account: @account, balance: 1)
        create(:model_price, provider: "OpenRouter", model: "llama", input_per_million: 1, output_per_million: 1)
        assign_with_fallback
        stub_request(:post, RESPONSES_URL).to_return(json(reply(status: "incomplete")))
        stub_request(:post, CHAT_URL).to_return(json({
          choices: [ { message: { content: "Which one?" }, finish_reason: "stop" } ],
          usage: { prompt_tokens: 1_000, completion_tokens: 0 }
        }))
        step

        assert_response :ok
        assert_equal [ %w[OpenAI failed], %w[OpenRouter finalized] ], UsageEvent.order(:provider).pluck(:provider, :status)
        assert_in_delta 1 - 0.001, credit.reload.balance, 1e-6
      end

      test "no other model is asked what one has refused" do
        assign_with_fallback
        [
          reply({ type: "message", content: [ { type: "refusal", refusal: "I can't help with that." } ] }),
          reply(status: "incomplete").merge(incomplete_details: { reason: "content_filter" })
        ].each do |refusal|
          stub_request(:post, RESPONSES_URL).to_return(json(refusal))
          assert_difference("UsageEvent.failed.count") { step }
          assert_response :bad_gateway
        end
        assert_not_requested :post, CHAT_URL
      end

      test "a refusal is told apart with every provider" do
        openrouter = create(:ai_provider, name: "OpenRouter", base_url: "https://openrouter.ai/api")
        anthropic = create(:ai_provider, name: "Anthropic", kind: "anthropic", base_url: "https://api.anthropic.com")
        {
          [ openrouter, CHAT_URL ] => [
            { choices: [ { message: { content: "" }, finish_reason: "content_filter" } ] },
            { choices: [ { message: { refusal: "I can't help with that." }, finish_reason: "stop" } ] }
          ],
          [ anthropic, MESSAGES_URL ] => [ { stop_reason: "refusal", content: [] } ]
        }.each do |(provider, url), refusals|
          assign("structuring", "model", { "supports_function_calling" => true }, provider: provider)
          config = Llm::ConfigResolver.call(function: :structuring, account: @account)
          refusals.each do |refusal|
            stub_request(:post, url).to_return(json(refusal))
            assert_raises(Llm::Refused) do
              Llm::Caller.converse(config, instructions: "", conversation: Llm::Conversation.new(SAID.map(&:deep_stringify_keys)), tools: [])
            end
          end
        end
      end

      test "what is said and what is on the screen never reach the request log" do
        filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
        logged = filter.filter("audio" => "RIFF", "instructions" => "Patient Ravi", "items" => SAID, "tools" => [ TOOL ])
        assert_equal [ "[FILTERED]" ], logged.values.uniq
      end

      private

      def assign(function, model, capabilities, provider: @openai, **attributes)
        ModelAssignment.where(function: function).destroy_all
        create(:model_assignment, function: function, **attributes,
                                  ai_model: create(:ai_model, ai_provider: provider, api_model_id: model, capabilities: capabilities))
      end

      def keep_conversation
        @account.update!(settings: { keep_conversations: true })
      end

      # OpenAI first, then a model that is reached through CHAT_URL.
      def assign_with_fallback
        openrouter = create(:ai_provider, name: "OpenRouter", base_url: "https://openrouter.ai/api")
        assign("structuring", "gpt-4.1-mini", { "supports_function_calling" => true },
               fallback_ai_model: create(:ai_model, ai_provider: openrouter, api_model_id: "llama",
                                                    capabilities: { "supports_function_calling" => true }))
      end

      def session_token(session = @session)
        Scribe::SessionToken.mint(session).first
      end

      def headers(token)
        { "Authorization" => "Bearer #{token}" }
      end

      def step(token: session_token, **params)
        post "/api/v2/scribe_sessions/#{@session.id}/responses",
             params: { instructions: "Help.", tools: [ TOOL ], items: SAID }.merge(params), headers: headers(token), as: :json
      end

      def say(seconds: 1, token: session_token, env: {}, **params)
        utterance({ audio: recording(seconds: seconds) }.merge(params), token: token, env: env)
      end

      def utterance(params, token: session_token, env: {})
        post "/api/v2/scribe_sessions/#{@session.id}/responses/utterances", params: params, headers: headers(token), env: env
      end

      # Silence, as the browser records it: 16 kHz, 16 bits, one channel.
      def recording(seconds: 1, type: "audio/wav", name: "speech.wav")
        samples = "\0" * (32_000 * seconds)
        header = [ "RIFF", 36 + samples.bytesize, "WAVE", "fmt ", 16, 1, 1, 16_000, 32_000, 2, 16, "data", samples.bytesize ]
        Rack::Test::UploadedFile.new(StringIO.new(header.pack("a4Va4a4VvvVVvva4V") + samples), type, true,
                                     original_filename: name)
      end

      def json(body)
        { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
      end

      def reply(*output, status: "completed")
        {
          status: status, output: output,
          usage: { input_tokens: 10_000, output_tokens: 100, input_tokens_details: { cached_tokens: 8_000 } }
        }
      end

      def output_of(call)
        { type: "function_call_output", call_id: call[:call_id], output: "Done" }
      end

      def assert_refused(what = nil)
        assert_response :unprocessable_entity, "expected #{what} to be refused"
        assert_equal "validation_error", response.parsed_body.dig("error", "code")
      end
    end
  end
end
