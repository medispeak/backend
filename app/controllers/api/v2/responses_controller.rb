module Api
  module V2
    # A voice assistant in the browser: it listens and acts itself, and asks here
    # what was said and what to do about it. It acts on one session that was
    # created for it, under either credential. See Responses.
    class ResponsesController < BaseController
      include SessionScoped

      ERROR_STATUS = {
        "validation_error" => :unprocessable_entity,
        "responses_not_configured" => :service_unavailable,
        "usage_limit_exceeded" => :payment_required,
        "insufficient_credit" => :payment_required,
        "provider_error" => :bad_gateway
      }.freeze

      before_action :load_session

      # POST /api/v2/scribe_sessions/:scribe_session_id/responses
      def create
        answer(Responses::Step, request.request_parameters)
      end

      # POST /api/v2/scribe_sessions/:scribe_session_id/responses/utterances
      def utterance
        answer(Responses::Utterance, params)
      end

      private

      def load_session
        @session = find_session(params[:scribe_session_id])
      end

      def answer(request_class, params)
        return if reject_expired(@session)
        return reject_mode unless @session.responses?

        outcome = request_class.new(session: @session, params: params).call
        after_reply(outcome.later) if outcome.later
        return render(json: outcome.data) if outcome.success?

        render_error(**outcome.error, status: ERROR_STATUS.fetch(outcome.error[:code]))
      end

      # Puma calls these once the answer is out. Other servers have to wait.
      def after_reply(task)
        tasks = request.env["rack.after_reply"]
        return task.call unless tasks

        tasks << -> { Rails.application.executor.wrap(&task) }
      end

      def reject_mode
        render_error(code: "validation_error", message: "This session was not created for responses", status: :conflict)
      end
    end
  end
end
