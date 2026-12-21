require "test_helper"

module Api
  module V2
    class InferenceTest < ActionDispatch::IntegrationTest
      DISCOVERY = "/api/v2/inference/capabilities"
      INFERENCE = "/api/v2/inference"
      MESSAGES = "https://api.anthropic.com/v1/messages"
      CHAT = "http://127.0.0.1:8123/v1/chat/completions"
      CAPABILITIES = { "supports_vision" => true, "can_structure" => true }.freeze
      TEXT_SCHEMA = {
        type: "object", additionalProperties: false, required: [ "title" ],
        properties: { title: { type: "string", minLength: 1, maxLength: 80 } }
      }.freeze
      IMAGE_SCHEMA = {
        type: "object", additionalProperties: false, required: [ "items" ],
        properties: {
          items: {
            type: "array", minItems: 2, maxItems: 2,
            items: {
              type: "object", additionalProperties: false, required: %w[index tone score selected],
              properties: {
                index: { type: "integer", minimum: 1, maximum: 2 },
                tone: { type: "string", enum: %w[dark light] },
                score: { type: "number", minimum: 0, maximum: 1 },
                selected: { type: "boolean" }
              }
            }
          }
        }
      }.freeze
      ITEM = { index: 1, tone: "light", score: 0.8, selected: true }.freeze
      ITEMS = [ ITEM, { index: 2, tone: "dark", score: 0.25, selected: false } ].freeze
      TEXT = "An illustrated guide to sustainable urban gardening."
      TITLE = "Urban gardens"

      setup do
        @token = create(:api_token)
        @account = @token.account
        @headers = { "Authorization" => "Bearer #{@token.raw_token}" }
        @provider = create(:ai_provider, name: "Anthropic", kind: "anthropic",
                                         base_url: "https://api.anthropic.com", api_key: "synthetic-key")
        @model = create(:ai_model, ai_provider: @provider, api_model_id: "claude-fixture", capabilities: CAPABILITIES)
        @assignment = create(:model_assignment, scope_type: "Account", scope_id: @account.id,
                                                function: "inference", ai_model: @model)
        @expected = { provider: "Anthropic", model: "claude-fixture" }
      end

      test "both endpoints require a live account bearer token, never browser or session credentials" do
        session_token, = Scribe::SessionToken.mint(create(:scribe_session, account: @account))
        [ nil, "Basic #{@token.raw_token}", "Bearer #{session_token}", "Bearer unknown",
          "Bearer #{create(:api_token, active: false).raw_token}",
          "Bearer #{create(:api_token, expires_at: 1.minute.ago).raw_token}" ].each do |auth|
          get DISCOVERY, headers: { "Authorization" => auth }
          assert_response :unauthorized
          post INFERENCE, headers: { "Authorization" => auth }, params: text_request, as: :json
          assert_response :unauthorized
        end
        @account.update!(status: "suspended")
        get DISCOVERY, headers: @headers
        assert_response :forbidden
        @account.update!(status: "active")
        @token.user.update!(account: create(:account))
        submit text_request
        assert_response :forbidden
      end

      test "opt-in resolution is isolated and ordered account, ancestor, system, then unavailable" do
        other = create(:api_token)
        get DISCOVERY, headers: { "Authorization" => "Bearer #{other.raw_token}" }
        assert_error 503, "inference_unavailable"

        parent = create(:account)
        @account.update!(parent: parent)
        system = create(:model_assignment, function: "inference", ai_model: make_model("all"))
        org = create(:model_assignment, scope_type: "Account", scope_id: parent.id,
                                        function: "inference", ai_model: make_model("org"))

        [ [ @assignment, "claude-fixture" ], [ org, "org" ], [ system, "all" ] ].each do |row, model|
          get DISCOVERY, headers: @headers
          assert_response :ok
          assert_equal({ "provider" => "Anthropic", "model" => model, "max_images" => 8 },
                       JSON.parse(response.body))
          assert_includes response.headers["Cache-Control"], "no-store"
          row.destroy!
        end
        get DISCOVERY, headers: @headers
        assert_error 503, "inference_unavailable"
        submit text_request
        assert_error 503, "inference_unavailable"
      end

      test "discovery lists usable alternatives in order with model-specific image limits and no routing options" do
        first = make_model("first")
        second = make_model("second")
        second.update!(capabilities: CAPABILITIES.except("supports_vision"))
        @assignment.update!(options: { inference_model_ids: [ second.id, first.id ], vertex_project: "private" })
        get DISCOVERY, headers: @headers
        assert_response :ok
        primary = @expected.merge(max_images: 8)
        assert_equal primary.merge(alternatives: [
          primary.merge(model: "second", max_images: 0), primary.merge(model: "first")
        ]).as_json, JSON.parse(response.body)
        assert_equal @model.api_model_id, ::Inference::Configuration.for(@account).api_model_id
        assert_equal @model.api_model_id, Llm::ConfigResolver.call(function: :inference, account: @account).api_model_id
        submit text_request.merge(inference_model_ids: [ second.id ])
        assert_error 422, "validation_error"

        first.destroy!
        second.update!(active: false)
        get DISCOVERY, headers: @headers
        assert_equal primary.as_json, JSON.parse(response.body)
        submit text_request.merge(model: "second")
        assert_error 409, "assignment_changed"
        submit text_request.merge(model: "first")
        assert_error 409, "assignment_changed"
        assert_not_requested :post, MESSAGES
      end

      test "selected provider supplies authorization, admission price and actual billed usage" do
        provider = create(:ai_provider, name: "Local", base_url: "http://127.0.0.1:8123/", api_key: "alternative-key")
        model = create(:ai_model, ai_provider: provider, api_model_id: "different", capabilities: CAPABILITIES)
        @assignment.update!(options: { inference_model_ids: [ model.id ] })
        selection = { provider: "Local", model: "different" }
        create(:model_price, **selection, input_per_million: 10, output_per_million: 20)
        credit = create(:account_credit, account: @account, balance: 0.01)

        submit image_request.merge(provider: "Local")
        assert_error 409, "assignment_changed"
        submit image_request.merge(model: "different")
        assert_error 409, "assignment_changed"
        submit image_request.merge(selection)
        assert_error 402, "insufficient_credit"
        assert_empty @account.usage_events

        credit.update!(balance: 1)
        stub = stub_request(:post, CHAT).with(headers: { "Authorization" => "Bearer alternative-key" }) do |req|
          assert_equal "different", JSON.parse(req.body)["model"]
          assert_not_includes req.body, "inference_model_ids"
          true
        end.to_return(chat({ items: ITEMS }.to_json), chat("bad"))
        submit image_request.merge(selection)
        assert_response :ok
        assert_equal selection.merge(output: { items: ITEMS }).as_json, JSON.parse(response.body)
        submit text_request.merge(selection)
        assert_error 502, "invalid_response"
        assert_requested stub, times: 2
        assert_not_requested :post, MESSAGES
        [ @account.usage_events.finalized.sole, @account.usage_events.failed.sole ].each do |event|
          assert_equal "Local", event.provider
          assert_equal "different", event.model
          assert_equal @token, event.api_token
          assert_equal BigDecimal("0.0014"), event.cost
        end
        assert_equal BigDecimal("0.9986"), credit.reload.balance
      end

      test "a usable alternative never takes over for an unavailable primary" do
        extra = create(:ai_model, capabilities: CAPABILITIES)
        @assignment.update!(options: { inference_model_ids: [ extra.id ] })
        [ { active: false }, { active: true, base_url: nil } ].each do |change|
          @provider.update!(change)
          get DISCOVERY, headers: @headers
          assert_error 503, "inference_unavailable"
          submit text_request.merge(provider: extra.ai_provider.name, model: extra.api_model_id)
          assert_error 503, "inference_unavailable"
        end
      end

      test "only the nearest assignment contributes alternatives and revocation is immediate" do
        system_extra = make_model("system-extra")
        create(:model_assignment, function: "inference", ai_model: make_model("system"),
               options: { inference_model_ids: [ system_extra.id ] })
        parent = create(:account)
        @account.update!(parent: parent)
        org_extra = make_model("org-extra")
        create(:model_assignment, function: "inference", ai_model: make_model("org"),
               scope_type: "Account", scope_id: parent.id, options: { inference_model_ids: [ org_extra.id ] })
        local = make_model("local")
        @assignment.update!(options: { inference_model_ids: [ local.id ] })
        other = create(:api_token)
        get DISCOVERY, headers: { "Authorization" => "Bearer #{other.raw_token}" }
        assert_equal "system-extra", JSON.parse(response.body).fetch("alternatives").sole.fetch("model")
        post INFERENCE, headers: { "Authorization" => "Bearer #{other.raw_token}" }, params: text_request.merge(model: "local"), as: :json
        assert_error 409, "assignment_changed"
        %w[org-extra system-extra].each do |name|
          submit text_request.merge(model: name)
          assert_error 409, "assignment_changed"
        end
        @assignment.update!(options: {})
        submit text_request.merge(model: "local")
        assert_error 409, "assignment_changed"
        @assignment.destroy!
        get DISCOVERY, headers: @headers
        assert_equal "org-extra", JSON.parse(response.body).fetch("alternatives").sole.fetch("model")
        assert_not_requested :post, MESSAGES
      end

      test "unusable and ambiguous alternatives cannot route and an ambiguous primary blocks the assignment" do
        extra = make_model("extra")
        other_provider = create(:ai_provider, name: "Other")
        other = create(:ai_model, ai_provider: other_provider, api_model_id: "extra", capabilities: CAPABILITIES)
        @assignment.update!(options: { inference_model_ids: [ extra.id, other.id ] })
        [ { active: false }, { active: true, base_url: "http://invalid.example" }, { base_url: "https://example.invalid", api_key: nil } ].each do |change|
          other_provider.update!(change)
          get DISCOVERY, headers: @headers
          assert_equal "Anthropic", JSON.parse(response.body).fetch("alternatives").sole.fetch("provider")
          submit text_request.merge(provider: "Other", model: "extra")
          assert_error 409, "assignment_changed"
        end
        other_provider.update!(name: @provider.name, api_key: "test-key")
        get DISCOVERY, headers: @headers
        assert_equal @expected.merge(max_images: 8).as_json, JSON.parse(response.body)
        submit text_request.merge(model: "extra")
        assert_error 409, "assignment_changed"
        other.update!(api_model_id: @model.api_model_id)
        get DISCOVERY, headers: @headers
        assert_error 503, "inference_unavailable"
        submit text_request
        assert_error 503, "inference_unavailable"
        assert_not_requested :post, MESSAGES
      end

      test "a malformed allowlist cannot route even if assignment validation was bypassed" do
        extra = make_model("other")
        @assignment.update_column(:options, { inference_model_ids: [ extra.id.to_s ] })
        get DISCOVERY, headers: @headers
        assert_error 503, "inference_unavailable"
        submit text_request.merge(model: "other")
        assert_error 503, "inference_unavailable"
        assert_not_requested :post, MESSAGES
      end

      test "changing the vision capability invalidates pending image requests but preserves text access" do
        [ nil, false, "true", 1 ].each do |flag|
          @model.update!(capabilities: CAPABILITIES.merge("supports_vision" => flag).compact)
          get DISCOVERY, headers: @headers
          assert_response :ok
          assert_equal @expected.merge(max_images: 0).as_json, JSON.parse(response.body)
          submit image_request
          assert_error 409, "assignment_changed"
        end
        assert_empty @account.usage_events
        assert_not_requested :post, MESSAGES

        stub_request(:post, MESSAGES).to_return(claude(title: TITLE))
        submit text_request
        assert_response :ok
        assert_equal @expected.merge(output: { title: TITLE }).as_json, JSON.parse(response.body)
      end

      test "ineligible assignments fail closed with no environment or system fallback" do
        create(:model_assignment, function: "inference", ai_model: make_model("system"))
        @model.update!(active: false)
        get DISCOVERY, headers: @headers
        assert_error 503, "inference_unavailable"
        @model.update!(active: true, capabilities: CAPABILITIES.merge("can_structure" => "false"))
        submit text_request
        assert_error 503, "inference_unavailable"
        @model.update!(capabilities: CAPABILITIES)
        [ { active: false }, { kind: "sarvam" }, { base_url: "http://external.invalid" },
          { base_url: nil }, { api_key: nil }, { api_key: "set-your-anthropic-api-key" } ].each do |change|
          original = @provider.attributes.slice(*change.keys.map(&:to_s))
          @provider.update!(change)
          submit text_request
          assert_error 503, "inference_unavailable"
          @provider.update!(original)
        end
      end

      test "stale confirmation and arbitrary routing are rejected before admission" do
        create(:account_credit, account: @account)
        assert_no_difference [ "UsageEvent.count", "CreditTransaction.count" ] do
          [ { provider: "Another" }, { model: "stranger" } ].each do |change|
            submit text_request.merge(change)
            assert_error 409, "assignment_changed"
          end
          [ { api_key: "x" }, { url: "https://other.invalid" }, { account_id: @account.id },
            { images: [] }, { model: nil }, { provider: "" }, { task: "custom" } ].each do |change|
            submit text_request.merge(change)
            assert_error 422, "validation_error"
          end
        end
      end

      test "refuses non-JSON, malformed, duplicate-key and excessive inputs" do
        post INFERENCE, headers: @headers, params: text_request
        assert_response :unsupported_media_type

        [ "[]", "null", "{", "/*comment*/#{text_request.to_json}", text_request.to_json.sub("{", '{"model":"wrong",') ].each do |body|
          post INFERENCE, headers: @headers.merge("Content-Type" => "application/json"), params: body
          assert_error 422, "validation_error"
        end
        [ [ :instructions, 16.kilobytes ], [ :input, 32.kilobytes ] ].each do |key, limit|
          [ "", " ", nil, 12, "é" * (limit / 2 + 1), "control\u0001" ].each do |invalid|
            submit text_request.merge(key => invalid)
            assert_error 422, "validation_error"
          end
        end
        [ nil, "512", true, 1.5, 0, -1, 4097 ].each do |budget|
          submit text_request.merge(max_tokens: budget)
          assert_error 422, "validation_error"
        end
        post "#{INFERENCE}?override=1", headers: @headers, params: image_request, as: :json
        assert_error 422, "validation_error"
        [ { images: nil }, { images: [] }, { images: [ png ] * 9 },
          { images: [ "data:image/png;base64,#{png}" ] }, { images: [ "nope" ] },
          { images: [ nil ] }, { images: [ png(width: 2049) ] }, { images: [ png(pixels: "\x00" * 300) ] },
          { images: [ Base64.strict_encode64(Base64.decode64(png) + "trailer") ] } ].each do |change|
          submit image_request.merge(change)
          assert_error 422, "validation_error"
        end
        assert_raises(::Inference::Request::TooLarge) do
          ::Inference::Request.read(StringIO.new(" " * (::Inference::Request::MAX_BYTES + 1)))
        end
      end

      test "requires a closed bounded output schema without references, arbitrary patterns or partial objects" do
        bad = [
          nil, true, [], {}, { type: "array", items: { type: "string" } },
          TEXT_SCHEMA.except(:additionalProperties), TEXT_SCHEMA.merge(additionalProperties: true),
          TEXT_SCHEMA.merge(required: []), TEXT_SCHEMA.merge(required: [ "missing" ]),
          TEXT_SCHEMA.merge("$ref" => "https://example.invalid/schema"),
          TEXT_SCHEMA.merge(properties: { title: { type: "string", pattern: ".*" } }),
          TEXT_SCHEMA.merge(properties: { title: { type: "string", enum: [ "x" * 16.kilobytes ] } }),
          TEXT_SCHEMA.merge(properties: { title: { type: "array" } }),
          TEXT_SCHEMA.merge(properties: { title: { type: "array", items: { "$ref" => "#" } } }),
          TEXT_SCHEMA.merge(properties: { title: { type: "string", minLength: -1 } })
        ]
        bad.each do |schema|
          submit text_request.merge(schema: schema)
          assert_error 422, "validation_error"
        end
        assert_empty @account.usage_events
        assert_not_requested :post, MESSAGES
      end

      test "accepts multibyte input and token budgets at their bounds" do
        stub = stub_request(:post, MESSAGES).to_return(claude(title: TITLE))
        [ 1, 4096 ].each do |budget|
          submit text_request.merge(instructions: "é" * 8.kilobytes, input: "é" * 16.kilobytes, max_tokens: budget)
          assert_response :ok
        end
        assert_requested stub, times: 2
      end

      test "no provider fallback even for a misconfigured assignment" do
        fallback = make_model("wrong")
        @assignment.fallback_ai_model = fallback
        assert_not @assignment.valid?
        @assignment.update_column(:fallback_ai_model_id, fallback.id)
        stub_request(:post, MESSAGES).to_return(status: 503)
        submit image_request
        assert_error 502, "provider_error"
        assert_requested :post, MESSAGES, times: 1
      end

      test "credit, per-user and inherited limits gate calls" do
        parent = create(:account)
        @account.update!(parent: parent)
        credit = create(:account_credit, account: @account, balance: 0)
        submit text_request
        assert_error 402, "insufficient_credit"
        credit.update!(balance: 100)
        create(:usage_event, account: @account, user: @token.user, total_tokens: 20, cost: 10, status: :finalized)
        %w[per_user subtree].each do |scope|
          limit = create(:usage_limit, account: parent, scope: scope, metric: "tokens", limit_value: 20)
          submit image_request
          assert_error 402, "usage_limit_exceeded"
          limit.destroy!
        end
      end

      test "Claude gets only ordered PNG blocks, no metadata, and one forced tool call" do
        create(:model_price, provider: @provider.name, model: @model.api_model_id,
                             input_per_million: 10, output_per_million: 20)
        credit = create(:account_credit, account: @account, balance: 1)
        stub = stub_request(:post, MESSAGES).with(headers: { "X-Api-Key" => "synthetic-key" }) do |req|
          body = JSON.parse(req.body)
          assert_equal @model.api_model_id, body["model"]
          assert_equal "extraction", body.dig("tool_choice", "name")
          assert_equal IMAGE_SCHEMA.as_json, body.dig("tools", 0, "input_schema")
          assert_equal image_request[:instructions], body["system"]
          assert_equal image_request[:max_tokens], body["max_tokens"]
          content = body.dig("messages", 0, "content")
          assert_equal [ "image", "image", "text" ], content.pluck("type")
          assert_equal [ png, png(value: 20) ], content.first(2).map { |part| part.dig("source", "data") }
          assert_equal "image/png", content.first.dig("source", "media_type")
          assert_equal image_request[:input], content.last["text"]
          true
        end.to_return(claude(items: ITEMS))

        assert_no_difference [ "ScribeSession.count", "ActiveStorage::Blob.count", "IdempotencyKey.count" ] do
          submit image_request
          assert_response :ok
        end
        assert_requested stub, times: 1
        assert_equal @expected.merge(output: { items: ITEMS }).as_json, JSON.parse(response.body)
        event = @account.usage_events.sole
        assert event.inference? && event.finalized?
        assert_equal @token, event.api_token
        assert_equal @token.user, event.user
        assert_equal 120, event.total_tokens
        assert_equal BigDecimal("0.0014"), event.cost
        assert_equal BigDecimal("0.9986"), credit.reload.balance
      end

      test "Claude receives separate instructions and text without documents or a cached response" do
        stub_request(:post, MESSAGES).with do |req|
          body = JSON.parse(req.body)
          assert_equal TEXT_SCHEMA.as_json, body.dig("tools", 0, "input_schema")
          assert_equal text_request[:instructions], body["system"]
          assert_equal TEXT, body["messages"].sole["content"]
          assert_not_includes req.body, "image/png"
          true
        end.to_return(claude(title: TITLE))
        @headers["Idempotency-Key"] = "ignored"
        assert_no_difference "IdempotencyKey.count" do
          submit text_request
          assert_response :ok
          assert_includes response.headers["Cache-Control"], "no-store"
          assert_equal @expected.merge(output: { title: TITLE }).as_json, JSON.parse(response.body)
        end
      end

      test "a self-hosted compatible model gets ordered image URLs and a separate text-only request" do
        use_compatible_model
        stub = stub_request(:post, CHAT).with(headers: { "Authorization" => "Bearer synthetic-key" }) do |req|
          body = JSON.parse(req.body)
          assert_equal "local-fixture", body["model"]
          schema = body.dig("response_format", "json_schema", "schema")
          assert_equal false, schema["additionalProperties"]
          content = body["messages"].last["content"]
          if content.is_a?(Array)
            assert_equal IMAGE_SCHEMA.as_json, schema
            urls = content.first(2).map { |part| part.dig("image_url", "url") }
            assert_equal [ png, png(value: 20) ].map { |s| "data:image/png;base64,#{s}" }, urls
            assert_equal "text", content.last["type"]
          else
            assert_equal TEXT_SCHEMA.as_json, schema
            assert_equal TEXT, content
          end
          true
        end.to_return(chat({ items: ITEMS }.to_json), chat({ title: TITLE }.to_json))

        submit image_request
        assert_response :ok
        assert_equal @expected.merge(output: { items: ITEMS }).as_json, JSON.parse(response.body)
        submit text_request
        assert_response :ok
        assert_equal @expected.merge(output: { title: TITLE }).as_json, JSON.parse(response.body)
        assert_requested stub, times: 2
        assert_equal [ 120, 120 ], @account.usage_events.finalized.pluck(:total_tokens)
      end

      test "Vertex requires an explicit project and location and uses the scoped OpenAI endpoint" do
        key = { client_email: "fixture@example.invalid", private_key: "synthetic-private" }.to_json
        @provider.update!(name: "Vertex", kind: "vertex_ai", base_url: nil, api_key: key)
        @model.update!(api_model_id: "gemini-fixture")
        @expected = { provider: @provider.name, model: @model.api_model_id }
        get DISCOVERY, headers: @headers
        assert_error 503, "inference_unavailable"
        @assignment.update!(options: { vertex_project: "fixture", vertex_location: "us-central1" })
        get DISCOVERY, headers: @headers
        assert_response :ok

        # The adapter adds reasoning headroom to its completion budget.
        create(:model_price, provider: @provider.name, model: @model.api_model_id, output_per_million: 10)
        credit = create(:account_credit, account: @account, balance: 0.10)
        submit image_request
        assert_error 402, "insufficient_credit"
        credit.update!(balance: 10)

        Llm::GoogleAccessToken.expects(:fetch).with(key).once.returns("short-lived-test-token")
        endpoint = "https://us-central1-aiplatform.googleapis.com/v1/projects/fixture/" \
                   "locations/us-central1/endpoints/openapi/chat/completions"
        stub_request(:post, endpoint).with(headers: { "Authorization" => "Bearer short-lived-test-token" }) do |req|
          body = JSON.parse(req.body)
          assert_equal "google/gemini-fixture", body["model"]
          instructions = body.dig("messages", 0, "content")
          assert_includes instructions, image_request[:instructions]
          assert_includes instructions, IMAGE_SCHEMA.to_json
          assert_equal "data:image/png;base64,#{png}", body.dig("messages", 1, "content", 0, "image_url", "url")
          assert_equal image_request[:input], body.dig("messages", 1, "content", 2, "text")
          assert_not_includes req.body, "synthetic-private"
          true
        end.to_return(json_response(
          choices: [ { finish_reason: "stop", message: { content: { items: ITEMS }.to_json } } ],
          usage: { prompt_tokens: 100, completion_tokens: 20, total_tokens: 130,
                   completion_tokens_details: { reasoning_tokens: 10 } }
        ))
        submit image_request
        assert_response :ok
        assert_equal @expected.merge(output: { items: ITEMS }).as_json, JSON.parse(response.body)
        assert_equal 130, @account.usage_events.finalized.sole.total_tokens
      end

      test "outputs outside the caller schema record provider spend without retrying or charging the account" do
        credit = create(:account_credit, account: @account, balance: 1)
        create(:model_price, provider: @provider.name, model: @model.api_model_id)
        invalid_images = [ { items: [ ITEM ] }, { items: ITEMS + [ ITEM ] }, { items: ITEMS, extra: true } ]
        invalid_images += [ ITEM.except(:score), ITEM.merge(index: 3), ITEM.merge(index: 1.5), ITEM.merge(tone: "unknown"),
                            ITEM.merge(score: -1), ITEM.merge(selected: "true"), ITEM.merge(extra: 15) ].map do |invalid|
          { items: [ invalid, ITEMS.last ] }
        end
        invalid_text = [ {}, { title: "" }, { title: "x" * 81 }, { title: TITLE, other: nil } ]
        responses = invalid_images + invalid_text
        stub = stub_request(:post, MESSAGES).to_return(*responses.map { |output| claude(output) })
        responses.size.times do |i|
          submit(i < invalid_images.size ? image_request : text_request)
          assert_error 502, "invalid_response"
        end
        assert_requested stub, times: responses.size
        assert_equal responses.size, @account.usage_events.failed.where(total_tokens: 120).count
        assert @account.usage_events.failed.sum(:cost).positive?
        assert_equal 1, credit.reload.balance
        assert_empty CreditTransaction.deduction
      end

      test "Claude refusals, truncation and missing tools stay distinct from unbilled transport errors" do
        usage = { input_tokens: 20, output_tokens: 10 }
        stub_request(:post, MESSAGES).to_return(
          *%w[refusal max_tokens tool_use].map { |reason| json_response(stop_reason: reason, content: [], usage: usage) },
          { status: 429 }, { status: 503 }
        ).then.to_timeout
        [ [ 502, "provider_refused" ], [ 502, "invalid_response" ], [ 502, "invalid_response" ],
          [ 429, "rate_limited" ], [ 502, "provider_error" ], [ 504, "provider_timeout" ] ].each do |status, code|
          submit text_request
          assert_error status, code
        end
        assert_equal [ 30, 30, 30 ], @account.usage_events.failed.pluck(:total_tokens)
      end

      test "compatible malformed content, truncation, refusal and incomplete shapes fail without repair" do
        use_compatible_model
        stub_request(:post, CHAT).to_return(
          chat("not-json"), chat("{}", reason: "length"), chat("{}", reason: "content_filter"),
          chat({ title: TITLE }.to_json, reason: nil), json_response(choices: [])
        )
        %w[invalid_response invalid_response provider_refused invalid_response invalid_response].each do |code|
          submit text_request
          assert_error 502, code
        end
        assert_equal 5, @account.usage_events.failed.count
        assert_equal 480, @account.usage_events.failed.sum(:total_tokens)
      end

      test "invalid usage cannot create negative charges or corrupt the ledger" do
        credit = create(:account_credit, account: @account, balance: 1)
        create(:model_price, provider: @provider.name, model: @model.api_model_id)
        invalid = [ [], { input_tokens: -1000 }, { input_tokens: 2**31 }, { output_tokens: [ 1 ] } ]
        stub_request(:post, MESSAGES).to_return(*invalid.map do |usage|
          json_response(stop_reason: "tool_use", content: [ { type: "tool_use", name: "extraction", input: { title: TITLE } } ],
                        usage: usage)
        end)
        invalid.size.times do
          submit text_request
          assert_error 502, "invalid_response"
        end
        assert_equal 1, credit.reload.balance
        assert_equal invalid.size, @account.usage_events.failed.where(total_tokens: 0, estimated: true).count
      end

      test "unknown fields, malformed bodies, images and provider error bodies never reach logs or errors" do
        use_compatible_model
        sensitive = "sensitive-fixture"
        buffer = StringIO.new
        logger = ActiveSupport::Logger.new(buffer)
        Rails.logger.broadcast_to(logger)
        stub_request(:post, CHAT).to_return(status: 400, body: "#{sensitive} synthetic-key")
        captured = capture_io do
          post INFERENCE, params: %({"unknown":"#{sensitive}"), headers: @headers.merge("Content-Type" => "application/json")
          assert_response 422
          submit text_request.merge(unknown: sensitive)
          assert_response 422
          post "#{INFERENCE}.json?routing=#{sensitive}", params: text_request, headers: @headers, as: :json
          assert_response 422
          submit image_request
          assert_error 502, "provider_error"
          submit text_request
          assert_error 502, "provider_error"
        end
        messages = [ response.body, buffer.string, *captured ].join
        [ @token.raw_token, sensitive, TEXT, image_request[:input], text_request[:instructions], png, "synthetic-key" ].each do |value|
          assert_not_includes messages, value
        end
      ensure
        Rails.logger.stop_broadcasting_to(logger)
      end

      private

      def text_request
        @expected.merge(instructions: "Suggest a short title.", input: TEXT, schema: TEXT_SCHEMA, max_tokens: 96)
      end

      def image_request
        @expected.merge(instructions: "Sort the images by brightness.", input: "Select the lightest image.",
                        schema: IMAGE_SCHEMA, max_tokens: 768, images: [ png(metadata: true), png(value: 20) ])
      end

      def submit(input)
        post INFERENCE, headers: @headers, params: input, as: :json
      end

      def assert_error(status, code)
        assert_response status
        assert_equal code, JSON.parse(response.body).dig("error", "code")
      end

      def make_model(name)
        create(:ai_model, ai_provider: @provider, api_model_id: name, capabilities: CAPABILITIES)
      end

      def use_compatible_model
        @provider.update!(name: "Local", kind: "openai_compatible", base_url: "http://127.0.0.1:8123/")
        @model.update!(api_model_id: "local-fixture", capabilities: CAPABILITIES.merge("supports_json_schema" => true))
        @expected = { provider: @provider.name, model: @model.api_model_id }
      end

      def claude(input)
        json_response(stop_reason: "tool_use", content: [ { type: "tool_use", name: "extraction", input: input } ],
                      usage: { input_tokens: 100, output_tokens: 20 })
      end

      def chat(content, reason: "stop")
        json_response(choices: [ { finish_reason: reason, message: { content: content } } ],
                      usage: { prompt_tokens: 100, completion_tokens: 20 })
      end

      def json_response(**body)
        { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
      end

      def png(value: 42, width: 1, pixels: nil, metadata: false)
        header = [ width, 1, 8, 0, 0, 0, 0 ].pack("NNCCCCC")
        bytes = "\x89PNG\r\n\x1a\n".b + chunk("IHDR", header)
        bytes << chunk("tEXt", "Title\0synthetic-private") if metadata
        bytes << chunk("IDAT", Zlib.deflate(pixels || [ 0, value ].pack("CC"))) << chunk("IEND", "")
        Base64.strict_encode64(bytes)
      end

      def chunk(type, data)
        [ data.bytesize ].pack("N") + type + data + [ Zlib.crc32(type + data) ].pack("N")
      end
    end
  end
end
