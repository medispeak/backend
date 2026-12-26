module Llm
  module Adapters
    # Adapter for OpenAI and any OpenAI-compatible endpoint (Groq, vLLM, Ollama,
    # LM Studio, self-hosted Whisper, …). The only thing that changes between
    # them is the Config (base_url + api_model_id + key) — the call code is
    # identical, which is what makes "run your own model" a config row.
    #
    # ruby-openai builds URLs as File.join(uri_base, api_version, path), so
    # Config#base_url must be the HOST base (no trailing /v1); api_version
    # defaults to "v1". For an endpoint already rooted at /v1, set
    # options[:api_version] = "".
    class OpenaiCompatible < Llm::Adapter
      def transcribe(audio_io, language: nil, mode: :transcribe, audio_seconds: 0, **_opts)
        started = monotonic
        params = { model: config.api_model_id, file: audio_io }
        params[:language] = language if language && mode.to_sym == :transcribe

        response =
          if mode.to_sym == :translate
            client.audio.translate(parameters: params)
          else
            client.audio.transcribe(parameters: params)
          end

        Llm::Result.new(
          text: response["text"],
          model: config.api_model_id,
          provider: config.provider_name || config.provider_kind.to_s,
          usage: Llm::Usage.new(audio_seconds: audio_seconds),
          latency_ms: elapsed_ms(started),
          raw: response
        )
      rescue Faraday::Error => e
        raise map_transport_error(e)
      end

      # `documents` structures straight from the source file instead of from
      # already-extracted text (Llm::Config#ocr_mode :extract_and_structure).
      def structure(messages:, schema:, documents: nil, max_tokens: nil, **_opts)
        started = monotonic
        params = { model: config.api_model_id, messages: with_documents(messages, documents) }
        params[:response_format] = json_schema_format(schema) if config.capability?(:supports_json_schema)
        params[output_budget_param] = output_budget(max_tokens) if max_tokens

        response = chat(params)
        choice = response.dig("choices", 0) || {}
        finish_reason = choice["finish_reason"]
        content = choice.dig("message", "content")

        # A 200 that stopped early (e.g. "length") carries truncated content;
        # don't trust it. Surface as a transient BadResponse so Caller falls back
        # — mirrors the Anthropic adapter's missing-tool-block handling. With
        # documents attached this is the same guard the OCR path uses, so a
        # refusal is Llm::Refused and is not retried on the fallback.
        if documents.present?
          guard_ocr_completion!(finish_reason, usage: usage_from(response["usage"]),
                                               latency_ms: elapsed_ms(started))
        elsif finish_reason && !%w[stop].include?(finish_reason.to_s)
          raise Llm::BadResponse, "model did not complete (finish_reason=#{finish_reason})"
        end

        Llm::Result.new(
          structured: content && parse_json(content),
          model: config.api_model_id,
          provider: config.provider_name || config.provider_kind.to_s,
          usage: usage_from(response["usage"]),
          finish_reason: finish_reason,
          latency_ms: elapsed_ms(started),
          raw: response
        )
      rescue Faraday::Error => e
        raise map_transport_error(e)
      end

      # Document OCR through the chat endpoint with multimodal content parts:
      # images as base64 data-URL image_url parts, PDFs as base64 file parts
      # (gpt-4o/4.1 family). Returns the full extracted text as Result#text.
      # max_tokens is supplied by OcrStage, sized from the page count. Sending
      # none left the extraction capped at whatever the endpoint's default
      # happened to be, which for a multi-page report is a truncation waiting to
      # happen. The parameter NAME depends on the endpoint — see
      # #output_budget_param.
      def ocr(documents:, prompt: nil, max_tokens: nil, **_opts)
        started = monotonic
        parts = [ { type: "text", text: prompt.to_s } ]
        documents.each { |doc| parts << document_part(doc) }

        params = {
          model: config.api_model_id,
          messages: [ { role: "user", content: parts } ]
        }
        params[output_budget_param] = output_budget(max_tokens) if max_tokens
        response = chat(params)
        choice = response.dig("choices", 0) || {}
        finish_reason = choice["finish_reason"]
        text = choice.dig("message", "content")
        usage = usage_from(response["usage"])
        elapsed = elapsed_ms(started)

        # Shared with the Anthropic adapter (Llm::Adapter#guard_ocr_completion!)
        # so one rule decides what "complete" means for every vision provider.
        # Both raises carry the usage: an unusable 200 is still a billed one.
        guard_ocr_completion!(finish_reason, usage: usage, latency_ms: elapsed)
        raise billed_ocr_error("provider returned no OCR text", usage: usage, latency_ms: elapsed) if text.blank?

        Llm::Result.new(
          text: text,
          model: config.api_model_id,
          provider: config.provider_name || config.provider_kind.to_s,
          usage: usage,
          finish_reason: finish_reason,
          latency_ms: elapsed,
          raw: response
        )
      rescue Faraday::Error => e
        raise map_transport_error(e)
      end

      def converse(instructions:, conversation:, tools:)
        started = monotonic
        response = openai? ? respond(instructions, conversation, tools) : chat_with_tools(instructions, conversation, tools)
        reply = openai? ? reply_of_responses(response) : reply_of_chat(response)
        attempt = {
          model: config.api_model_id, provider: config.provider_name || config.provider_kind.to_s,
          usage: usage_from(response["usage"]), latency_ms: elapsed_ms(started)
        }
        guard_converse_completion!(reply[:finish_reason], **attempt)

        Llm::Result.new(**attempt, **reply, raw: response)
      rescue Faraday::Error => e
        raise map_transport_error(e)
      end

      # Someone waits for each step, so a model that can think keeps it short,
      # however long it may take over a document.
      BRIEF = "low".freeze

      OPENAI_HOST = "api.openai.com".freeze
      # The gpt-4o family — including the default OCR model, gpt-4o-mini — caps
      # completions at 16,384 tokens and 400s anything above it. gpt-4.1 and the
      # reasoning models allow more; declare that in capabilities.max_output_tokens.
      DEFAULT_OUTPUT_CEILING = 16_384
      # Reasoning tokens count against the same output budget as the answer;
      # OpenAI's guidance is to reserve ~25k for them.
      REASONING_HEADROOM = 25_000

      private

      def chat(params)
        params[:reasoning_effort] ||= config.reasoning_effort if config.reasoning_effort
        params[:service_tier] = config.service_tier if config.service_tier
        client.chat(parameters: params)
      end

      def output_budget(max_tokens)
        max_tokens = max_tokens.to_i + REASONING_HEADROOM if config.reasoning_effort
        clamp_ocr_budget(max_tokens)
      end

      # Which request field carries the OCR output budget.
      #
      # OpenAI deprecated `max_tokens` in favour of `max_completion_tokens` and
      # its newer models (the o-series, GPT-5) reject the old name outright, so
      # an OCR assignment to one of those would 400 on every call. Every current
      # OpenAI model accepts the new name. The wider OpenAI-compatible world has
      # not caught up uniformly — Ollama only knows `max_tokens`, OpenRouter
      # varies by route — so anything that is not api.openai.com keeps the name
      # that is universally understood there. Decided by host, not model id,
      # because the same model id can be reached through either kind of endpoint.
      def output_budget_param
        openai? ? :max_completion_tokens : :max_tokens
      end

      # Its regional hosts are named eu.api.openai.com and the like.
      def openai?
        URI.parse(config.base_url.to_s).host.to_s.end_with?(OPENAI_HOST)
      rescue URI::InvalidURIError
        false
      end

      # OpenAI's newer models call functions only through its Responses API, which
      # other providers do not have.
      def respond(instructions, conversation, tools)
        params = {
          model: config.api_model_id, instructions: instructions, input: response_items(conversation),
          tools: tools.map { |tool| { type: "function", strict: false, **tool.symbolize_keys } },
          # It keeps every response for a month otherwise.
          store: false,
          service_tier: config.service_tier
        }
        params[:reasoning] = { effort: BRIEF } if config.reasoning_effort
        client.json_post(path: "/responses", parameters: params.compact)
      end

      def reply_of_responses(response)
        output = Array(response["output"])
        parts = output.flat_map { |item| Array(item["content"]) }
        texts = parts.filter_map { |part| part["text"] if part["type"] == "output_text" }
        calls = output.select { |item| item["type"] == "function_call" }
        # A refusal counts as completed there.
        refusal = "refusal" if parts.any? { |part| part["type"] == "refusal" }
        {
          finish_reason: refusal || response.dig("incomplete_details", "reason") || response["status"], text: texts.join("\n"),
          tool_calls: calls.map { |call| call.slice("type", "call_id", "name", "arguments").symbolize_keys }
        }
      end

      def response_items(conversation)
        conversation.turns.flat_map do |turn|
          message = { role: turn.role, content: turn.text } if turn.text.present?
          calls = turn.calls.map do |call|
            { type: "function_call", call_id: call[:id], **call.slice(:name, :arguments) }
          end
          results = turn.results.map { |result| { type: "function_call_output", call_id: result[:id], output: result[:output] } }
          [ message, *calls, *results ].compact
        end
      end

      def chat_with_tools(instructions, conversation, tools)
        params = { model: config.api_model_id, messages: chat_messages(instructions, conversation) }
        params[:tools] = tools.map { |tool| { type: "function", function: tool } } if tools.any?
        params[:reasoning_effort] = BRIEF if config.reasoning_effort
        chat(params)
      end

      def reply_of_chat(response)
        choice = response.dig("choices", 0) || {}
        refusal = "refusal" if choice.dig("message", "refusal").present?
        {
          finish_reason: refusal || choice["finish_reason"], text: choice.dig("message", "content"),
          tool_calls: Array(choice.dig("message", "tool_calls")).map { |call| function_call(call) }
        }
      end

      def chat_messages(instructions, conversation)
        turns = conversation.turns.flat_map do |turn|
          next [ { role: turn.role, content: turn.text } ] if turn.calls.empty?

          calls = turn.calls.map do |call|
            { id: call[:id], type: "function", function: call.slice(:name, :arguments) }
          end
          results = turn.results.map { |result| { role: "tool", tool_call_id: result[:id], content: result[:output] } }
          [ { role: "assistant", content: turn.text.presence, tool_calls: calls }, *results ]
        end
        [ { role: "system", content: instructions }, *turns ]
      end

      def function_call(call)
        {
          type: "function_call", call_id: call["id"],
          name: call.dig("function", "name"), arguments: call.dig("function", "arguments").to_s
        }
      end

      # Prepends the source documents to the first user turn, so the model reads
      # the file and fills the schema in one call.
      def with_documents(messages, documents)
        return messages if documents.blank?

        parts = documents.map { |doc| document_part(doc) }
        first_user = messages.index { |m| (m[:role] || m["role"]).to_s == "user" }
        return messages unless first_user

        messages.each_with_index.map do |message, i|
          next message unless i == first_user

          text = message[:content] || message["content"]
          { role: "user", content: parts + [ { type: "text", text: text.to_s } ] }
        end
      end

      def document_part(doc)
        data_url = "data:#{doc[:content_type]};base64,#{Base64.strict_encode64(doc[:data])}"
        if doc[:content_type] == "application/pdf"
          { type: "file", file: { filename: doc[:filename].presence || "document.pdf", file_data: data_url } }
        else
          { type: "image_url", image_url: { url: data_url } }
        end
      end

      # A 200 whose content is not valid JSON is a truncated/garbled response,
      # not a transport error. Map it to a transient BadResponse so Caller falls
      # back — mirrors the Anthropic adapter.
      def parse_json(content)
        JSON.parse(content)
      rescue JSON::ParserError => e
        raise Llm::BadResponse, "provider returned unparseable JSON content: #{e.message}"
      end

      def client
        @client ||= new_client
      end

      # Without the gem's own logging: it prints whole error bodies, and those can
      # quote what a patient said.
      def new_client
        OpenAI::Client.new(client_options) do |connection|
          connection.builder.delete(OpenAI::MiddlewareErrors)
        end
      end

      def client_options
        opts = {
          access_token: config.api_key,
          uri_base: config.base_url,
          request_timeout: config.request_timeout
        }
        opts[:organization_id] = config.organization_id if config.organization_id
        opts[:api_version] = config.options[:api_version] if config.options.key?(:api_version)
        opts
      end

      def json_schema_format(core_schema)
        {
          type: "json_schema",
          json_schema: { name: "extraction", strict: true, schema: to_openai_strict(core_schema) }
        }
      end

      # OpenAI strict mode requires: additionalProperties:false, EVERY property
      # listed in `required`, and "optional" expressed as a nullable type union.
      # The core schema marks fields optional via `required: []`; here we promote
      # all keys to required and make their types nullable so the model may still
      # return null for unknown fields.
      def to_openai_strict(schema)
        return schema unless schema.is_a?(Hash) && schema[:properties].is_a?(Hash)

        props = schema[:properties].transform_values { |prop| nullable(prop) }
        schema.merge(
          additionalProperties: false,
          properties: props,
          required: props.keys.map(&:to_s)
        )
      end

      def nullable(prop)
        return prop unless prop.is_a?(Hash) && prop.key?(:type)

        type = prop[:type]
        new_type = type.is_a?(Array) ? (type | [ "null" ]) : [ type, "null" ]
        prop.merge(type: new_type)
      end

      def usage_from(usage)
        return Llm::Usage.new(estimated: true) if usage.nil?

        Llm::Usage.new(
          input_tokens: usage["prompt_tokens"] || usage["input_tokens"] || 0,
          output_tokens: usage["completion_tokens"] || usage["output_tokens"] || 0,
          cached_input_tokens: (usage["prompt_tokens_details"] || usage["input_tokens_details"])&.dig("cached_tokens")
        )
      end
    end
  end
end
