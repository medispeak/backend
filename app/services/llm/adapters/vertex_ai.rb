module Llm
  module Adapters
    # Adapter for Google Cloud's Vertex AI platform, authenticated with a
    # service account (the provider's api_key holds the service-account key
    # JSON; an optional regional base_url sets a provider-wide region).
    #
    # * structure / ocr — Gemini (and other Model Garden chat models) through
    #   Vertex's OpenAI-compatible endpoint, so the request/response handling is
    #   inherited from OpenaiCompatible. Bare model ids ("gemini-3.5-flash-lite")
    #   default to the "google/" publisher prefix; explicit prefixes are kept.
    #   Both images and PDFs are sent as base64 data-URL image_url parts
    #   (Vertex rejects OpenAI's `type: "file"` part).
    # * transcribe — Gemini generateContent with the audio inline, in
    #   `vertex_location`. It has no translate task: a :translate request is
    #   refused as a transient BadResponse so Llm::Caller hands it to the
    #   fallback. Chirp is deliberately not supported: it is only served from
    #   the `us`/`eu` multi-regions, which India-resident projects cannot use.
    #
    # Region precedence (chat, OCR and ASR):
    #   1. Assignment options[:vertex_location]
    #   2. Regional AiProvider#base_url (https://<region>-aiplatform.googleapis.com)
    #   3. ENV["VERTEX_AI_LOCATION"]
    #   4. DEFAULT_VERTEX_LOCATION ("asia-south1")
    #
    # Assignment options (all optional):
    #   vertex_project   — defaults to ENV["VERTEX_AI_PROJECT"] or the key's project_id.
    #   vertex_location  — region for chat, OCR and ASR, default "asia-south1".
    #   phrase_list      — domain terms added to the ASR prompt (max 1000).
    class VertexAi < OpenaiCompatible
      DEFAULT_VERTEX_LOCATION = "asia-south1".freeze
      MAX_PHRASES = 1000
      # Gemini 2.5+ and 3.x on Vertex accept up to 65,536 output tokens
      # (verified live: 65,537 is rejected); override via capabilities.max_output_tokens.
      DEFAULT_OUTPUT_CEILING = 65_536
      SEGMENT_PATTERN = /\A[a-z0-9][a-z0-9-]*\z/
      REGIONAL_HOST_PATTERN = /\A([a-z0-9][a-z0-9-]*)-aiplatform\.googleapis\.com\z/i

      def transcribe(audio_io, language: nil, mode: :transcribe, audio_seconds: 0, **_opts)
        if mode.to_sym == :translate
          raise Llm::BadResponse, "Vertex AI transcription does not support translate mode"
        end

        mime = Gemini::MIME_TYPES[audio_extension(audio_io).presence || ".webm"]
        raise Llm::BadResponse, "unsupported audio format for Vertex AI: #{audio_extension(audio_io).inspect}" unless mime

        started = monotonic
        body = aiplatform_client.post(generate_path, generate_body(audio_io, mime, language)).body
        raise Llm::BadResponse, "non-generation response from Vertex AI" unless body.is_a?(Hash)

        usage = gemini_usage(body, audio_seconds)
        candidate = Array(body["candidates"]).first
        reason = candidate&.dig("finishReason")
        # A block or a cut-off carries no usable transcript but was billed.
        unless candidate && reason == "STOP"
          raise billed_ocr_error(
            "Vertex AI transcription did not complete (finishReason=#{reason || body.dig('promptFeedback', 'blockReason') || 'none'})",
            usage: usage, latency_ms: elapsed_ms(started)
          )
        end

        # Silence legitimately returns empty text ("If there is no speech,
        # output nothing"); skip internal thought parts if a thinking model ran.
        text = Array(candidate.dig("content", "parts"))
               .select { |part| part.is_a?(Hash) && !part["thought"] }
               .filter_map { |part| part["text"] }
               .join
               .strip

        Llm::Result.new(
          text: text,
          model: config.api_model_id,
          provider: config.provider_name || config.provider_kind.to_s,
          usage: usage,
          latency_ms: elapsed_ms(started),
          raw: body
        )
      rescue Faraday::Error => e
        raise map_transport_error(e)
      end

      private

      def chat(params)
        super(params.merge(model: openapi_model_id))
      end

      def openapi_model_id
        id = config.api_model_id.to_s
        id.include?("/") ? id : "google/#{id}"
      end

      # Vertex's OpenAI-compatible chat endpoint rejects OpenAI's `type: "file"`
      # part with 400 INVALID_ARGUMENT, and accepts both images and PDFs as a
      # base64 data-URL `image_url` part (verified live).
      def document_part(doc)
        {
          type: "image_url",
          image_url: { url: "data:#{doc[:content_type]};base64,#{Base64.strict_encode64(doc[:data])}" }
        }
      end

      # Gemini 2.5+ and 3.x on Vertex think by default and draw reasoning tokens
      # out of max_tokens even when capabilities.reasoning_effort is unset.
      def output_budget(max_tokens)
        clamp_ocr_budget(max_tokens.to_i + REASONING_HEADROOM)
      end

      # Vertex's OpenAI-compatible endpoint reports Gemini thinking tokens in
      # completion_tokens_details.reasoning_tokens WITHOUT including them in
      # completion_tokens (prompt + completion + reasoning == total_tokens), and
      # bills them at the output rate.
      def usage_from(usage)
        return Llm::Usage.new(estimated: true) unless usage.is_a?(Hash)

        input = (usage["prompt_tokens"] || usage["input_tokens"]).to_i
        completion = (usage["completion_tokens"] || usage["output_tokens"]).to_i
        reasoning = usage.dig("completion_tokens_details", "reasoning_tokens").to_i
        total = usage["total_tokens"].to_i
        output = reasoning.positive? && input + completion < total ? completion + reasoning : completion

        Llm::Usage.new(input_tokens: input, output_tokens: output)
      end

      def generate_path
        model = CGI.escape(config.api_model_id.to_s.delete_prefix("google/"))
        "/v1/projects/#{CGI.escape(project)}/locations/#{vertex_location}/publishers/google/models/#{model}:generateContent"
      end

      def generate_body(audio_io, mime, language)
        generation = { temperature: 0 }
        # 2.5 Flash thinks by default; transcription gains nothing from it.
        generation[:thinkingConfig] = { thinkingBudget: 0 } if config.api_model_id.to_s.include?("flash")
        {
          contents: [ { role: "user", parts: [
            { text: transcription_prompt(language) },
            { inlineData: { mimeType: mime, data: Base64.strict_encode64(audio_io.read) } }
          ] } ],
          generationConfig: generation
        }
      end

      # Without the script instruction Gemini romanises Indic speech and varies
      # its spelling between runs.
      def transcription_prompt(language)
        prompt = +"Transcribe this audio verbatim, in the language(s) spoken (code-mixing is allowed). " \
                  "Write each Indian language in its own native script, not in Latin letters. " \
                  "Do not translate or summarise. Output only the transcript text. " \
                  "If there is no speech, output nothing."
        prompt << " The expected language is #{language}." unless language.blank? || language.to_s.casecmp?("auto")
        prompt << " Domain terms that may occur: #{phrases.join(', ')}." if phrases.any?
        prompt
      end

      def phrases
        Array(config.options[:phrase_list]).map(&:to_s).reject(&:blank?).first(MAX_PHRASES)
      end

      def gemini_usage(body, audio_seconds)
        meta = body["usageMetadata"]
        return Llm::Usage.new(audio_seconds: audio_seconds, estimated: true) unless meta.is_a?(Hash)

        seconds = audio_seconds.to_f.positive? ? audio_seconds : gemini_audio_tokens(meta) / Gemini::AUDIO_TOKENS_PER_SECOND
        Llm::Usage.new(
          input_tokens: meta["promptTokenCount"].to_i,
          output_tokens: meta["candidatesTokenCount"].to_i + meta["thoughtsTokenCount"].to_i,
          audio_seconds: seconds
        )
      end

      def gemini_audio_tokens(meta)
        Array(meta["promptTokensDetails"])
          .select { |d| d.is_a?(Hash) && d["modality"].to_s.casecmp?("AUDIO") }
          .sum { |d| d["tokenCount"].to_i }
      end

      def audio_extension(audio_io)
        path = audio_io.respond_to?(:path) ? audio_io.path.to_s : ""
        File.extname(path).downcase
      end

      # The token expires after one hour; rebuild each client so a long-lived
      # Rails process never retains a stale Authorization header.
      def client
        OpenAI::Client.new(client_options)
      end

      def client_options
        {
          access_token: access_token,
          uri_base: openapi_base,
          api_version: "",
          request_timeout: config.request_timeout
        }
      end

      def openapi_base
        "https://#{aiplatform_host}/v1/projects/#{CGI.escape(project)}/locations/#{vertex_location}/endpoints/openapi"
      end

      def vertex_location
        raw = config.options[:vertex_location].presence ||
              location_from_base_url(config.base_url) ||
              ENV["VERTEX_AI_LOCATION"].presence ||
              DEFAULT_VERTEX_LOCATION
        segment(raw.to_s.strip.downcase, "vertex_location")
      end

      def location_from_base_url(url)
        return nil if url.blank?

        host = URI.parse(url.to_s.strip).host.to_s.downcase
        host[REGIONAL_HOST_PATTERN, 1]
      rescue URI::InvalidURIError
        nil
      end

      def aiplatform_host
        vertex_location == "global" ? "aiplatform.googleapis.com" : "#{vertex_location}-aiplatform.googleapis.com"
      end

      # Locations land in the request host, so only plain DNS-label text is allowed.
      def segment(value, name)
        value = value.to_s
        raise Llm::Error, "invalid #{name}: #{value.inspect}" unless value.match?(SEGMENT_PATTERN)

        value
      end

      def project
        value = config.options[:vertex_project].presence ||
                ENV["VERTEX_AI_PROJECT"].presence ||
                Llm::GoogleAccessToken.project_id(credentials)
        raise Llm::Error, "Vertex AI project is unknown: set vertex_project or use a key with project_id" if value.blank?

        value.to_s
      end

      def credentials
        config.api_key.presence || ENV["VERTEX_AI_CREDENTIALS"].presence
      end

      def access_token
        raise Llm::Error, "Vertex AI credentials are missing: set the provider api_key or VERTEX_AI_CREDENTIALS" if credentials.blank?

        Llm::GoogleAccessToken.fetch(credentials)
      end

      def aiplatform_client
        Faraday.new(url: "https://#{aiplatform_host}") do |f|
          f.request :json
          f.response :json
          f.response :raise_error
          f.options.timeout = config.request_timeout
          f.headers["Authorization"] = "Bearer #{access_token}"
        end
      end
    end
  end
end
