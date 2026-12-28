module Llm
  # Immutable, resolved configuration for one function call (asr/structuring).
  # Built by ConfigResolver (DB) or DefaultConfigProvider (ENV).
  #
  # The API key is resolved lazily: pass either an `api_key` string or an
  # `api_key_resolver` callable (so resolver unit tests need no real key, and
  # decryption is deferred out of the resolver).
  class Config
    attr_reader :provider_kind, :provider_name, :api_model_id, :base_url,
                :organization_id, :request_timeout, :capabilities, :options,
                :fallback

    def initialize(provider_kind:, api_model_id:, base_url:,
                   provider_name: nil,
                   request_timeout: 120, organization_id: nil,
                   capabilities: {}, options: {}, fallback: nil,
                   api_key: nil, api_key_resolver: nil)
      @provider_kind = provider_kind.to_sym
      # Human-readable provider NAME (e.g. "OpenAI") — the price book keys on it,
      # and it's what the usage ledger should show. provider_kind alone is not
      # unique (OpenAI + OpenRouter are both :openai_compatible).
      @provider_name = provider_name
      @api_model_id = api_model_id
      @base_url = base_url
      @organization_id = organization_id
      @request_timeout = request_timeout
      @capabilities = capabilities || {}
      @options = options || {}
      @fallback = fallback
      @api_key_value = api_key
      @api_key_resolver = api_key_resolver
      freeze
    end

    # Lazily resolved so secrets are read/decrypted only when a call is made.
    def api_key
      @api_key_value || (@api_key_resolver && @api_key_resolver.call)
    end

    # A copy for a caller who can't wait as long as a job can. The fallback gets
    # as much time again.
    def within(seconds)
      dup.limit_timeout(seconds)
    end

    def capability?(name)
      !!@capabilities[name.to_sym] || !!@capabilities[name.to_s]
    end

    # OpenAI reasoning effort ("low"/"medium"/"high"), from the model row only:
    # the fallback inherits the assignment's options and may 400 on the param.
    def reasoning_effort
      value = @capabilities[:reasoning_effort] || @capabilities["reasoning_effort"]
      value.to_s unless value.to_s.strip.empty?
    end

    # OpenAI processing tier ("fast", "ultrafast", "flex", ...), sent as
    # `service_tier`. From the model row only, like reasoning_effort: the
    # fallback inherits assignment options, and a tier one model supports
    # (ultrafast is Sol/Astra only) 400s on another.
    def service_tier
      value = @capabilities[:service_tier] || @capabilities["service_tier"]
      value.to_s unless value.to_s.strip.empty?
    end

    # ASR task mode, derived from the resolved assignment options:
    #   :transcribe (default) — keep the spoken language (incl. code-mix).
    #   :translate            — Whisper translates the audio to English.
    # Set options["asr_mode"] = "translate" on the ASR ModelAssignment (at any
    # scope: Page > Template > Account > System) for a client whose form fills
    # must be English — e.g. Malayalam/English code-mix consults feeding an
    # English EHR. Only Whisper-family models (OpenAI whisper-1, self-hosted
    # Whisper) support :translate, and it always targets English. Any absent or
    # unknown value falls back to the safe :transcribe default.
    def asr_mode
      mode_of(:asr_mode) || :transcribe
    end

    # The same for a voice assistant, where options["responses_asr_mode"] comes
    # first. It works on an English screen, so it can be handed English while the
    # account's notes stay in the language that was spoken.
    def responses_asr_mode
      mode_of(:responses_asr_mode) || asr_mode
    end

    # How a document session spends its OCR call:
    #   :extract (default)            — read the document to text, then structure
    #                                   from that text. Two calls; the extracted
    #                                   text is persisted as the Transcript.
    #   :extract_and_structure        — one vision call straight to the form
    #                                   fields. No text is emitted, so there is
    #                                   no audit trail — and that is the saving:
    #                                   output tokens cost ~6x input, and the
    #                                   text is the bulk of them.
    # Set options["ocr_mode"] on the OCR ModelAssignment. The orchestrator gates
    # it further (single output, few pages, capable model); anything absent or
    # unknown falls back to :extract.
    def ocr_mode
      value = (@options[:ocr_mode] || @options["ocr_mode"]).to_s
      value == "extract_and_structure" ? :extract_and_structure : :extract
    end

    protected

    def limit_timeout(seconds)
      @request_timeout = [ @request_timeout, seconds ].min
      @fallback = @fallback&.within(seconds)
      freeze
    end

    private

    def mode_of(option)
      value = (@options[option] || @options[option.to_s]).to_s
      value.to_sym if %w[transcribe translate].include?(value)
    end
  end
end
