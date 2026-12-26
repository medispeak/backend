module Responses
  # What every request of a voice assistant has in common: the account must be allowed to
  # spend, each billed provider attempt is metered, and a provider's failure
  # becomes an answer the browser can act on.
  class Request
    # Credit an account must hold before a request, in its own currency.
    MINIMUM_CREDIT = 0.01
    # Somebody waits for the answer, and so does a web thread.
    PATIENCE_SECONDS = 20

    # `later` is what nobody has to wait for, if anything.
    Outcome = Struct.new(:data, :error, :later, keyword_init: true) do
      def success?
        error.nil?
      end
    end

    def initialize(session:, params:)
      @session = session
      @params = params
    end

    def call
      return failure("validation_error", problem) if problem
      return failure("responses_not_configured", "No #{function} model of this account can do this") unless configured?

      limit = Metering::LimitGuard.check(account: @session.account, user: @session.user)
      return failure("usage_limit_exceeded", limit.violation.limit.reached_message) unless limit.ok?
      return failure("insufficient_credit", "Account has insufficient credit") unless affordable?

      result = perform
      result.discarded.each { |attempt| meter_failure(attempt) }
      Metering::QuotaGuard.deduct!(meter(result))
      keep_conversation(result) if @session.account.keep_conversations?
      Outcome.new(data: serialize(result), later: @later)
    rescue Llm::Error => e
      [ *e.discarded, e ].each { |attempt| meter_failure(attempt) }
      Rails.logger.error("Responses: #{function} failed for session=#{@session.id}: #{e.class}: #{reason(e)}")
      failure("provider_error", "The AI service could not answer")
    end

    private

    def config
      @config ||= Llm::ConfigResolver.call(function: function, account: @session.account).within(PATIENCE_SECONDS)
    end

    # Whoever waits gets the answer, also when it cannot be kept. The lock orders
    # requests that keep the same thing.
    def keep_conversation(result)
      @session.with_lock { keep(result) }
    rescue StandardError => e
      log_not_kept(function, e)
    end

    def log_not_kept(what, error)
      Rails.logger.error("Responses: #{what} not kept for session=#{@session.id}: #{error.class}")
    end

    # What follows the colon is the provider's, and can quote the conversation.
    def reason(error)
      error.message[/\A[^:]*/]
    end

    def affordable?
      Metering::QuotaGuard.affordable?(account: @session.account, estimate: MINIMUM_CREDIT)
    end

    def failure(code, message)
      Outcome.new(error: { code: code, message: message })
    end

    # Our cost, but the account is not charged for an attempt that gave nothing.
    def meter_failure(error)
      meter(error, status: :failed) if error.billable?
    end

    def meter(attempt, status: :finalized)
      Metering::UsageRecorder.record(
        account: @session.account, function: function, result: attempt, status: status,
        api_token: @session.api_token, scribe_session: @session
      )
    end
  end
end
