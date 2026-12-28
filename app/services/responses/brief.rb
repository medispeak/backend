module Responses
  # What a voice assistant's client brings for the model: its instructions and the
  # functions it can carry out. Checked here because both end up in a provider
  # request that the account pays for.
  class Brief
    MAX_INSTRUCTIONS = 20_000
    MAX_TOOLS = 32
    MAX_TOOLS_BYTES = 40_000

    attr_reader :instructions

    def initialize(params)
      @instructions = params["instructions"].presence || ""
      @tools = params["tools"] || []
    end

    # The first problem with it, or nil.
    def error
      return "instructions must be text of at most #{MAX_INSTRUCTIONS} characters" unless valid_instructions?

      "tools must be at most #{MAX_TOOLS} named functions" unless valid_tools?
    end

    # Copies only these keys, so a caller cannot pass a tool that the provider
    # would run itself against a URL of the caller's choosing.
    def functions
      @tools.map { |tool| tool.slice("name", "description", "parameters") }
    end

    private

    def valid_instructions?
      @instructions.is_a?(String) && @instructions.length <= MAX_INSTRUCTIONS
    end

    def valid_tools?
      @tools.is_a?(Array) && @tools.size <= MAX_TOOLS && @tools.all? { |tool| function?(tool) } &&
        @tools.to_json.bytesize <= MAX_TOOLS_BYTES
    end

    def function?(tool)
      tool.is_a?(Hash) && tool.values_at("name", "description").all?(String) &&
        tool["name"].match?(/\A[a-z][a-z0-9_]{0,63}\z/) && tool["parameters"].is_a?(Hash)
    end
  end
end
