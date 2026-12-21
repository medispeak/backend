module Inference
  # Discovery and submission must agree on the same usable destination. Do
  # not test availability by contacting the provider or minting a token.
  class Configuration
    LOCAL_HOSTS = %w[localhost 127.0.0.1 ::1 host.docker.internal host.lima.internal].freeze

    def self.for(account)
      choices_for(account).first
    end

    def self.choices_for(account)
      configs = Llm::ConfigResolver.new(function: :inference, account: account).inference_configs
      return [] unless configs.any? && new(configs.first).usable?

      [ configs.first, *configs.drop(1).select { |config| new(config).usable? } ]
    end

    def initialize(config)
      @config = config
    end

    def usable?
      return false unless @config.request_timeout.positive? && Request.identifier?(@config.provider_name) &&
        Request.identifier?(@config.api_model_id) && @config.api_key.present? && !@config.api_key.start_with?("set-your-")
      return explicit_vertex_destination? if @config.provider_kind == :vertex_ai

      uri = URI.parse(@config.base_url.to_s)
      uri.is_a?(URI::HTTP) && uri.host.present? && !uri.userinfo && !uri.query && !uri.fragment &&
        (uri.is_a?(URI::HTTPS) || LOCAL_HOSTS.include?(uri.hostname))
    rescue URI::InvalidURIError, ActiveRecord::Encryption::Errors::Base, Llm::Error
      false
    end

    private

    def explicit_vertex_destination?
      # The Vertex adapter constructs its own Google URL. Require both
      # assignment options to bypass its ENV/default lookup paths.
      Llm::GoogleAccessToken.new(@config.api_key).credentials
      %i[vertex_project vertex_location].all? do |key|
        value = @config.options[key]
        value.is_a?(String) && Llm::Adapters::VertexAi::SEGMENT_PATTERN.match?(value)
      end
    end
  end
end
