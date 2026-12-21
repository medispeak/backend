module Api
  module V2
    class InferenceController < BaseController
      before_action :require_account_token!
      before_action :authorize_inference!
      before_action :resolve_inference!

      def capabilities
        primary, *alternatives = @configs.map do |config|
          assignment(config).merge(max_images: max_images(config))
        end
        primary[:alternatives] = alternatives if alternatives.any?
        render json: primary
      end

      def create
        unless request.media_type == "application/json"
          return render_error(code: "validation_error", message: "Send application/json.", status: :unsupported_media_type)
        end

        input = Inference::Request.read(request.body)
        config = @configs.find { |choice| input.provider == choice.provider_name && input.model == choice.api_model_id }
        unless config && input.documents.length <= max_images(config)
          return render_error(code: "assignment_changed", message: "Refresh the inference assignment and confirm again.",
                              status: :conflict)
        end

        inference = Inference::Generate.new(config: config, api_token: current_api_token, input: input)
        return unless admit?(inference.estimate)

        render json: assignment(config).merge(output: inference.call)
      rescue Inference::Request::TooLarge
        render_error(code: "validation_error", message: "Request exceeds 24 MiB.", status: 413)
      rescue Inference::Request::Invalid
        invalid_request
      rescue Llm::RateLimited
        render_error(code: "rate_limited", message: "The provider is busy. Try later.", status: :too_many_requests)
      rescue Llm::Timeout
        render_error(code: "provider_timeout", message: "The provider timed out.", status: :gateway_timeout)
      rescue Llm::Refused
        render_error(code: "provider_refused", message: "The provider declined this request.", status: :bad_gateway)
      rescue Inference::Generate::InvalidResponse
        invalid_response
      rescue Llm::Error => e
        return invalid_response if e.billable?

        render_error(code: "provider_error", message: "The inference provider is unavailable.", status: :bad_gateway)
      end

      private

      def authorize_inference!
        response.set_header("Cache-Control", "no-store")
        return head :unauthorized unless request.authorization.to_s.match?(/\ABearer \S+\z/i)
        return head :forbidden unless current_account&.status == "active" && current_api_token.user.account_id == current_account.id

        invalid_request if request.get_header("medispeak.inference_query")
      end

      def resolve_inference!
        @configs = Inference::Configuration.choices_for(current_account)
        return if @configs.any?

        render_error(code: "inference_unavailable", message: "Configure an active inference assignment.",
                     status: :service_unavailable)
      end

      def assignment(config)
        { provider: config.provider_name, model: config.api_model_id }
      end

      def max_images(config)
        config.capabilities[:supports_vision] == true ? Inference::Request::MAX_IMAGES : 0
      end

      def admit?(estimate)
        limits = Metering::LimitGuard.check(account: current_account, user: current_api_token.user, estimated_cost: estimate)
        unless limits.ok?
          render_error(code: "usage_limit_exceeded", message: "Usage limit reached.", status: :payment_required)
          return false
        end
        return true if Metering::QuotaGuard.hold!(account: current_account, estimate: estimate).ok?

        render_error(code: "insufficient_credit", message: "Insufficient account credit.", status: :payment_required)
        false
      end

      def invalid_request
        render_error(code: "validation_error", message: "Invalid structured inference request.",
                     status: 422)
      end

      def invalid_response
        render_error(code: "invalid_response", message: "The provider returned an invalid response.",
                     status: :bad_gateway)
      end

      # The base handler logs exception messages. An SDK or JSON error can
      # include the underlying request or response, so record only its class.
      def handle_global_exception(error)
        Rails.logger.error("Inference request failed (#{error.class})")
        render_error(code: "internal_error", message: "Inference request failed.", status: :internal_server_error)
      end
    end
  end
end
