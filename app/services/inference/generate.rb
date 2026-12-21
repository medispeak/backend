module Inference
  # One structured call to the confirmed destination. No session, stored
  # document, fallback provider, response repair or automatic retry.
  class Generate
    class InvalidResponse < StandardError; end

    def initialize(config:, api_token:, input:)
      @config = config
      @token = api_token
      @request = input
    end

    # Estimate input from the supplied text, schema and image count. Reserve
    # provider-specific output headroom. Only actual successful usage is charged.
    def estimate
      tokens = @request.instructions.bytesize + @request.input.bytesize + JSON.generate(@request.schema).bytesize +
        2048 * @request.documents.size
      budget = Llm::Registry.adapter_for(@config).output_budget(@request.max_tokens)
      usage = Llm::Usage.new(input_tokens: tokens, output_tokens: budget)
      cost = Metering::PriceBook.cost(function: :inference, usage: usage,
                                      provider: @config.provider_name, model: @config.api_model_id)
      [ cost[:cost], BigDecimal("0.000001") ].max
    end

    def call
      result = Llm::Caller.structure(@config, messages: messages, schema: @request.schema, strict: true,
                                    documents: @request.documents, max_tokens: @request.max_tokens)
      unless result.structured.is_a?(Hash) && JSONSchemer.schema(@request.schema).valid?(result.structured)
        record(result, :failed)
        raise InvalidResponse
      end

      UsageEvent.transaction do
        event = record(result, :finalized)
        Metering::QuotaGuard.deduct!(event)
      end
      result.structured
    rescue Llm::Error => e
      # Record provider spend for unusable completions without charging the account.
      record(e, :failed) if e.billable?
      raise
    end

    private

    def record(attempt, status)
      Metering::UsageRecorder.record(account: @token.account, api_token: @token,
                                     function: :inference, result: attempt, status: status)
    end

    def messages
      instructions = @request.instructions
      # Claude gets a forced tool. Compatible servers without native schema
      # support need the shape in the prompt. Always validate the response.
      unless @config.provider_kind == :anthropic || @config.capability?(:supports_json_schema)
        instructions += "\nReturn only JSON matching this schema:\n#{JSON.generate(@request.schema)}"
      end
      [ { role: "system", content: instructions }, { role: "user", content: @request.input } ]
    end
  end
end
