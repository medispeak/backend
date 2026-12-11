module Llm
  module Adapters
    # Adapter for Google's Gemini speech-to-text models (gemini-transcribe-1)
    # served by the Gemini API's Interactions surface:
    # POST {base_url}/v1beta/interactions with a JSON body that carries the audio
    # inline as base64; auth is the "x-goog-api-key" header. Verified live
    # 2026-12-11: WebM/Opus (the browser recorder's segments), Ogg, WAV, MP3,
    # M4A/MP4 and ADTS AAC are all accepted as-is, so no remux is needed. Inline
    # payloads are capped at 100 MB; ScribeSession caps audio at 25 MB (~33 MB as
    # base64), so the Files API upload path is never required.
    #
    # The model auto-detects among 93 languages (code-switching included), so
    # no hint is the default. A hint is passed through as a BCP-47 code — bare
    # ("hi") and regional ("en-IN") forms were both accepted live. Assignment
    # options[:phrase_list] (the same key MAI-Transcribe uses, so a fallback
    # between the two keeps its biasing) becomes custom_vocabulary.
    #
    # Gemini Transcribe has no translate task: a :translate request is refused
    # before any audio is sent, as a transient BadResponse, so Llm::Caller
    # hands it to the fallback (Whisper) rather than returning source-language
    # text to a client whose forms must be English.
    #
    # ASR is billed per audio minute. Gemini bills tokens, and its usage block
    # counts audio at a fixed 25 tokens/second (exact on the live probe), so
    # the duration is derived from it when the caller could not measure one.
    # Token counts are kept on the Usage for reconciliation.
    #
    # Transcription only: Gemini chat/vision models are reached through their
    # OpenAI-compatible endpoint as an openai_compatible provider.
    class Gemini < Llm::Adapter
      # Overridable via options[:gemini_api_version] so the Interactions API
      # leaving beta is a config edit. Namespaced because ConfigResolver
      # forwards the primary's options to the fallback config.
      DEFAULT_API_VERSION = "v1beta".freeze

      AUDIO_TOKENS_PER_SECOND = 25.0

      # Gemini rejects requests with more custom-vocabulary terms than this.
      MAX_VOCABULARY_TERMS = 1000

      # audio extension -> a mime_type on the Interactions API's AudioContent
      # enum. MP4 audio is the M4A container.
      MIME_TYPES = {
        ".webm" => "audio/webm", ".weba" => "audio/webm",
        ".ogg" => "audio/ogg", ".oga" => "audio/ogg", ".opus" => "audio/opus",
        ".mp3" => "audio/mp3", ".mpeg" => "audio/mpeg", ".mpga" => "audio/mpeg",
        ".m4a" => "audio/m4a", ".mp4" => "audio/m4a", ".aac" => "audio/aac",
        ".wav" => "audio/wav", ".flac" => "audio/flac",
        ".aiff" => "audio/aiff", ".aif" => "audio/aiff"
      }.freeze

      def transcribe(audio_io, language: nil, mode: :transcribe, audio_seconds: 0, **_opts)
        if mode.to_sym == :translate
          raise Llm::BadResponse, "Gemini Transcribe does not support translate mode"
        end

        mime_type = mime_type_for(audio_io)
        raise Llm::BadResponse, "unsupported audio format for Gemini: #{extension(audio_io).inspect}" unless mime_type

        started = monotonic
        response = client.post(interactions_path, request_body(audio_io, mime_type, language))
        body = response.body

        # A 200 that is not an Interaction (HTML gateway page, an unexpected
        # JSON shape) would otherwise surface as an empty transcript; route it
        # through the transient fallback machinery instead.
        unless body.is_a?(Hash) && body["steps"].is_a?(Array)
          raise Llm::BadResponse, "non-interaction response from Gemini"
        end

        usage = usage_for(body, audio_seconds)

        # "incomplete" means the output was cut short; anything else that is
        # not "completed" produced no usable transcript. Either way the call
        # was billed, so the error carries the usage.
        unless body["status"] == "completed"
          raise billed_ocr_error(
            "Gemini transcription did not complete (status=#{body['status']})",
            usage: usage, latency_ms: elapsed_ms(started)
          )
        end

        Llm::Result.new(
          text: text_parts(body).map { |c| c["text"].to_s }.join("\n"),
          language: detected_language(body),
          model: config.api_model_id,
          provider: config.provider_name || config.provider_kind.to_s,
          usage: usage,
          latency_ms: elapsed_ms(started),
          raw: body
        )
      rescue Faraday::Error => e
        raise map_transport_error(e)
      end

      def structure(*)
        raise Llm::BadResponse, "Gemini adapter supports transcription only"
      end

      private

      def request_body(audio_io, mime_type, language)
        body = {
          model: config.api_model_id,
          input: [ { type: "audio", data: Base64.strict_encode64(audio_io.read), mime_type: mime_type } ],
          # Patient audio: do not keep the interaction on Google's side for
          # later retrieval (the API stores by default). Accepted live.
          store: false
        }

        transcription = {}
        code = language_code(language)
        transcription[:language_codes] = [ code ] if code
        vocabulary = Array(config.options[:phrase_list]).map(&:to_s).reject(&:blank?).first(MAX_VOCABULARY_TERMS)
        transcription[:custom_vocabulary] = vocabulary if vocabulary.any?
        body[:generation_config] = { transcription_config: transcription } if transcription.any?
        body
      end

      # nil and the portable "auto" hint keep auto-detect (AsrStage already
      # strips "auto"; guarded here as well like the other ASR adapters).
      def language_code(language)
        return nil if language.blank? || language.to_s.casecmp?("auto")

        language.to_s
      end

      def text_parts(body)
        body["steps"].select { |s| s.is_a?(Hash) && s["type"] == "model_output" }
                     .flat_map { |s| Array(s["content"]) }
                     .select { |c| c.is_a?(Hash) && c["type"] == "text" }
      end

      # Gemini reports language on word_info annotations, and only when it
      # auto-detected (a hinted request carries none). Advisory: a malformed
      # annotation is skipped, never raised on, so a good transcript is kept.
      def detected_language(body)
        text_parts(body).flat_map { |c| Array(c["annotations"]) }
                        .find { |a| a.is_a?(Hash) && a["type"] == "word_info" && a["language_code"].present? }
                        &.dig("language_code")
      end

      def usage_for(body, audio_seconds)
        usage = body["usage"]
        return Llm::Usage.new(audio_seconds: audio_seconds, estimated: true) unless usage.is_a?(Hash)

        seconds = audio_seconds.to_f.positive? ? audio_seconds : audio_tokens(usage) / AUDIO_TOKENS_PER_SECOND
        Llm::Usage.new(
          input_tokens: usage["total_input_tokens"],
          output_tokens: usage["total_output_tokens"],
          audio_seconds: seconds
        )
      end

      def audio_tokens(usage)
        Array(usage["input_tokens_by_modality"])
          .select { |m| m.is_a?(Hash) && m["modality"] == "audio" }
          .sum { |m| m["tokens"].to_i }
      end

      # An IO without a path is assumed to be the browser recorder's WebM, as
      # the other ASR adapters do.
      def mime_type_for(audio_io)
        MIME_TYPES[extension(audio_io).presence || ".webm"]
      end

      def extension(audio_io)
        path = audio_io.respond_to?(:path) ? audio_io.path.to_s : ""
        File.extname(path).downcase
      end

      def interactions_path
        "/#{CGI.escape(config.options[:gemini_api_version].presence || DEFAULT_API_VERSION)}/interactions"
      end

      def client
        @client ||= Faraday.new(url: config.base_url) do |f|
          f.request :json
          f.response :json
          f.response :raise_error
          f.options.timeout = config.request_timeout
          f.headers["x-goog-api-key"] = config.api_key
        end
      end
    end
  end
end
